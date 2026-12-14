// SPDX-License-Identifier: GPL-3.0-or-later
// AppleVideoToolboxParavirtualizationDriver's user client, as reims-vgpu's guest kext answers it
// (its RgfxVtService, "Decided" 17 of its design), over the GPU's host instead of a device: a
// message's bytes and the surfaces it lends lie in the surface RAM, where the host reads them in
// place (gpu_link.h's kVtSend); the host's messages come back on a connection of this process's
// (kVtListen), which a thread of ikernel's routes to the clients here, as the kext routes them.
//
// The client's five selectors:
//  0  one scalar in (the bytes asked), three out: its message buffer of at least that, at most
//     RGFX_VT_MESSAGE_MAX, and the process's addresses of the buffer and its host-message queue,
//     an IOSharedDataQueue of kQueueBytes;
//  1, 2  a 16-byte session UUID in: registered, or let go of (and the host told `-uui`);
//  3  the message's length and up to five IOSurface IDs in, its status out (also the return);
//  4  the host messages kept while the queue was full moved into it.
// Its notification port, type 0, set once, is the queue's.
#include "vt.h"

#include <pthread.h>
#include <sys/mman.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <condition_variable>
#include <deque>
#include <map>
#include <mutex>

#include "gpu.h"
#include "gpu_link.h"
#include "ipc.h"
#include "iosurface.h"
#include "log.h"
#include "signals.h"
#include "vm.h"

namespace idroid::vt {
namespace {

constexpr int32_t kIOReturnSuccess = 0;
constexpr int32_t kIOReturnNoMemory = static_cast<int32_t>(0xe00002bd);
constexpr int32_t kIOReturnNoResources = static_cast<int32_t>(0xe00002be);
constexpr int32_t kIOReturnBadArgument = static_cast<int32_t>(0xe00002c2);
constexpr int32_t kIOReturnUnsupported = static_cast<int32_t>(0xe00002c7);
constexpr int32_t kIOReturnTimeout = static_cast<int32_t>(0xe00002d6);
constexpr int32_t kParameterErr = -12902;  // kVTParameterErr, RGFX_VT_STATUS_MALFORMED

constexpr uint64_t kMessageMax = 10485760;  // RGFX_VT_MESSAGE_MAX
constexpr uint64_t kHostMessageMax = 16384;  // RGFX_VT_HOST_MESSAGE_MAX
constexpr uint32_t kQueueBytes = 0x8014;     // the kext's queue, two host messages of the most
constexpr uint64_t kQueueMapping = 0xc000;   // header, entries and appendix, in 16 KiB pages
constexpr uint64_t kPage = 16384;
constexpr size_t kKeptMax = 256;
constexpr uint32_t kHeaderBytes = 48;  // a `vtpv` message's header; its UUID at 16

using Uuid = std::array<uint8_t, 16>;

uint32_t be32(const uint8_t* p) { return uint32_t(p[0]) << 24 | uint32_t(p[1]) << 16 | uint32_t(p[2]) << 8 | p[3]; }
uint64_t be64(const uint8_t* p) { return uint64_t(be32(p)) << 32 | be32(p + 4); }
constexpr uint32_t fourcc(const char (&s)[5]) {
  return uint32_t(uint8_t(s[0])) << 24 | uint32_t(uint8_t(s[1])) << 16 | uint32_t(uint8_t(s[2])) << 8 | uint8_t(s[3]);
}

struct Client {
  uint32_t conn;
  // The message buffer (a block of the surface RAM), its capacity as asked, and the page after
  // it, where the client's own `-uui`s are written.
  uint32_t block = 0;
  uint64_t buffer = 0, capacity = 0, ram_at = 0, forget = 0, forget_at = 0;
  uint32_t* queue = nullptr;  // the IOSharedDataQueue: size, head, tail, entries
  uint32_t port = 0;
  std::vector<Uuid> routes;  // in registration order, a UUID as often as registered
  std::deque<std::vector<uint8_t>> kept;
  bool gone = false;
  std::mutex sending;  // one send at a time, as the kext's sendLock
};

std::mutex g_lock;  // the clients, their routes, queues and kept messages; the lends
std::map<uint32_t, Client*> g_clients;
std::map<uint64_t, uint32_t> g_lends;  // lend name -> IOSurface id
uint64_t g_last_lend = 0;
bool g_listening = false;
// The serial of the last host message this process's listener routed.
std::mutex g_serial_lock;
std::condition_variable g_serial_changed;
uint64_t g_serial = 0;

Client* client_of(uint32_t conn) {
  auto it = g_clients.find(conn);
  return it == g_clients.end() ? nullptr : it->second;
}

// IOSharedDataQueue::enqueue, and its data-available message where the queue was empty (lock
// held). False where it is full.
bool enqueue(Client& c, const uint8_t* data, uint32_t size) {
  uint32_t* q = c.queue;
  const uint32_t head = __atomic_load_n(&q[1], __ATOMIC_ACQUIRE);
  const uint32_t tail = __atomic_load_n(&q[2], __ATOMIC_ACQUIRE);
  uint8_t* entries = reinterpret_cast<uint8_t*>(q + 3);
  const uint32_t entry = size + 4;
  uint32_t new_tail;
  if (tail >= head) {
    if (kQueueBytes - tail >= entry) {
      memcpy(entries + tail, &size, 4);
      memcpy(entries + tail + 4, data, size);
      new_tail = tail + entry;
    } else if (head > entry) {
      memcpy(entries, &size, 4);
      memcpy(entries + 4, data, size);
      if (kQueueBytes - tail >= 4) memcpy(entries + tail, &size, 4);  // the reader wraps
      new_tail = entry;
    } else {
      return false;
    }
  } else if (head - tail > entry) {
    memcpy(entries + tail, &size, 4);
    memcpy(entries + tail + 4, data, size);
    new_tail = tail + entry;
  } else {
    return false;
  }
  __atomic_store_n(&q[2], new_tail, __ATOMIC_RELEASE);
  if (c.port && (tail == head || tail == __atomic_load_n(&q[1], __ATOMIC_ACQUIRE))) {
    uint32_t msg[6] = {20 /*MAKE_SEND*/, 24, c.port, 0, 0, 0};
    ipc::kernel_send(c.port, 20, reinterpret_cast<const uint8_t*>(msg), sizeof msg);
  }
  return true;
}

// A host message to client `c` (lock held): queued, or kept while the queue is full.
void deliver(Client& c, const uint8_t* data, uint32_t size) {
  if (c.gone || !c.queue) return;
  if (c.kept.empty() && enqueue(c, data, size)) return;
  if (c.kept.size() < kKeptMax) c.kept.emplace_back(data, data + size);
  else logf("ikernel: VideoToolbox: a host message dropped, %zu kept for connection %u", c.kept.size(), c.conn);
}

// One host message, routed as the kext routes it.
void route(const uint8_t* m, uint32_t length) {
  std::lock_guard<std::mutex> hold(g_lock);
  if (length >= 8 && be32(m + 4) == fourcc("rels")) {
    // The host lets go of lends: those of this process's (the others' are theirs).
    if (length < 16 || be32(m) != length || (length - 8) % 8) return;
    for (uint32_t at = 8; at + 8 <= length; at += 8) {
      auto it = g_lends.find(be64(m + at));
      if (it == g_lends.end()) continue;
      iosurface::unlend(it->second);
      g_lends.erase(it);
    }
    return;
  }
  if (length < kHeaderBytes || be32(m) < kHeaderBytes || be32(m + 4) != fourcc("vtpv")) return;
  if (be32(m + 8) == fourcc("Bye!")) {
    // To every route, its UUID in the message.
    std::vector<uint8_t> copy(m, m + length);
    for (auto& [conn, c] : g_clients)
      for (const Uuid& u : c->routes) {
        memcpy(copy.data() + 16, u.data(), 16);
        deliver(*c, copy.data(), length);
      }
    return;
  }
  Uuid uuid;
  memcpy(uuid.data(), m + 16, 16);
  for (auto& [conn, c] : g_clients)
    for (const Uuid& u : c->routes)
      if (u == uuid) {
        deliver(*c, m, length);
        break;
      }
}

// The listener: the host's messages, routed, until the host's end.
void* listen_loop(void* arg) {
  const int fd = static_cast<int>(reinterpret_cast<intptr_t>(arg));
  std::vector<uint8_t> bytes(kHostMessageMax);
  for (;;) {
    gpulink::VtHostMessage h;
    if (!gpulink::read_exact(fd, &h, sizeof h) || h.magic != gpulink::kVtHostMagic || h.length > kHostMessageMax ||
        !gpulink::read_exact(fd, bytes.data(), h.length))
      break;
    route(bytes.data(), h.length);
    {
      std::lock_guard<std::mutex> hold(g_serial_lock);
      g_serial = h.serial;
    }
    g_serial_changed.notify_all();
  }
  ::close(fd);
  std::lock_guard<std::mutex> hold(g_lock);
  g_listening = false;
  return nullptr;
}

// The listener, once a process (lock held).
bool listen() {
  if (g_listening) return true;
  const int fd = gpu::vt_listen();
  if (fd < 0) return false;
  pthread_t t;
  if (create_host_thread(&t, nullptr, listen_loop, reinterpret_cast<void*>(static_cast<intptr_t>(fd))) != 0) {
    ::close(fd);
    return false;
  }
  pthread_detach(t);
  g_listening = true;
  return true;
}

// Waits for the listener to have routed the host's messages through `serial` (a send's replies
// are the client's before its status, as the kext's are).
void routed_through(uint64_t serial) {
  std::unique_lock<std::mutex> hold(g_serial_lock);
  g_serial_changed.wait_for(hold, std::chrono::milliseconds(500), [&] { return g_serial >= serial; });
}

// Posts `length` bytes at `at` in the surface RAM with `count` lends (c.sending held).
int32_t post(uint64_t at, uint64_t length, const gpulink::VtSurface* lends, uint32_t count, int32_t* status,
             bool* posted) {
  gpulink::VtSend m = {};
  m.length = length;
  m.at = at;
  m.count = count;
  for (uint32_t i = 0; i < count; i++) m.s[i] = lends[i];
  uint64_t serial = 0;
  *status = kParameterErr;
  const int32_t r = gpu::vt_send(m, status, &serial);
  *posted = r == kIOReturnSuccess || r == kIOReturnTimeout;
  if (r == kIOReturnSuccess) routed_through(serial);
  return r;
}

// Tells the host the client let go of `uuid` (c.sending held).
void forget(Client& c, const Uuid& uuid) {
  if (!c.forget) return;
  uint8_t* m = reinterpret_cast<uint8_t*>(c.forget);
  memset(m, 0, kHeaderBytes);
  const uint8_t head[12] = {0, 0, 0, 0x30, 'v', 't', 'p', 'v', '-', 'u', 'u', 'i'};
  memcpy(m, head, sizeof head);
  memcpy(m + 16, uuid.data(), 16);
  int32_t status;
  bool posted;
  post(c.forget_at, kHeaderBytes, nullptr, 0, &status, &posted);
}

int32_t size_buffer(Client& c, uint64_t asked, std::vector<uint64_t>& out) {
  if (asked > kMessageMax) return kIOReturnBadArgument;
  std::lock_guard<std::mutex> sending(c.sending);
  if (!c.buffer || asked > c.capacity) {
    const uint64_t bytes = asked ? (asked + kPage - 1) / kPage * kPage : kPage;
    uint32_t block;
    uint64_t addr, at;
    if (!iosurface::ram_block(bytes + kPage, &block, &addr, &at)) return kIOReturnNoMemory;
    if (c.block) iosurface::ram_block_free(c.block);
    c.block = block, c.buffer = addr, c.ram_at = at;
    c.forget = addr + bytes, c.forget_at = at + bytes;
    c.capacity = asked;
  }
  out[0] = c.capacity;
  out[1] = c.buffer;
  out[2] = reinterpret_cast<uint64_t>(c.queue);
  return kIOReturnSuccess;
}

int32_t send(Client& c, const std::vector<uint64_t>& in, std::vector<uint64_t>& out) {
  std::lock_guard<std::mutex> sending(c.sending);
  const uint64_t length = in[0];
  int32_t status = kParameterErr;
  int32_t r = kIOReturnSuccess;
  gpulink::VtSurface lends[5];
  uint32_t count = 0;
  if (!c.buffer || length > c.capacity) r = kIOReturnBadArgument;
  else if (length == 0) r = kIOReturnNoMemory;
  for (size_t i = 1; r == kIOReturnSuccess && i < in.size(); i++) {
    const uint32_t id = static_cast<uint32_t>(in[i]);
    if (!id) continue;
    if (!iosurface::lend(id, &lends[count])) {
      r = static_cast<int32_t>(kParameterErr);
      break;
    }
    {
      std::lock_guard<std::mutex> hold(g_lock);
      uint64_t name;
      do name = (uint64_t(getpid()) << 32) | (++g_last_lend & 0xffffffff);
      while (g_lends.count(name) || !(name & 0xffffffff));
      lends[count].lend = name;
      g_lends[name] = id;
    }
    count++;
  }
  bool posted = false;
  if (r == kIOReturnSuccess) r = post(c.ram_at, length, lends, count, &status, &posted);
  if (!posted) {
    // Nothing reached the host: the lends are let go of at once.
    std::lock_guard<std::mutex> hold(g_lock);
    for (uint32_t i = 0; i < count; i++) {
      g_lends.erase(lends[i].lend);
      iosurface::unlend(lends[i].id);
    }
  }
  out[0] = static_cast<uint64_t>(static_cast<int64_t>(status));
  return r != kIOReturnSuccess ? r : status;
}

}  // namespace

bool offered() { return gpu::present() && gpu::vt_offered(); }

int32_t open(uint32_t conn) {
  if (!offered()) return kIOReturnUnsupported;
  uint64_t addr = 0;
  if (vm::map_anon(&addr, kQueueMapping, 0, 1 /*ANYWHERE*/, PROT_READ | PROT_WRITE) != 0) return kIOReturnNoMemory;
  auto* c = new Client;
  c->conn = conn;
  c->queue = reinterpret_cast<uint32_t*>(addr);
  c->queue[0] = kQueueBytes;
  std::lock_guard<std::mutex> hold(g_lock);
  if (!listen()) {
    vm::deallocate(addr, kQueueMapping);
    delete c;
    return kIOReturnNoResources;
  }
  g_clients[conn] = c;
  return kIOReturnSuccess;
}

int32_t set_port(uint32_t conn, uint32_t type, uint32_t port) {
  std::lock_guard<std::mutex> hold(g_lock);
  Client* c = client_of(conn);
  if (!c) return kIOReturnBadArgument;
  if (type != 0) return kIOReturnUnsupported;
  if (c->port) return kIOReturnBadArgument;
  c->port = port;
  return kIOReturnSuccess;
}

int32_t method(uint32_t conn, uint32_t selector, const std::vector<uint64_t>& in, const std::string& struct_in,
               std::vector<uint64_t>& out) {
  Client* c;
  {
    std::lock_guard<std::mutex> hold(g_lock);
    c = client_of(conn);
  }
  if (!c) return kIOReturnBadArgument;
  switch (selector) {
    case 0:
      if (in.size() != 1 || out.size() < 3) return kIOReturnBadArgument;
      out.resize(3);
      return size_buffer(*c, in[0], out);
    case 1:
    case 2: {
      if (struct_in.size() != 16) return kIOReturnBadArgument;
      Uuid u;
      memcpy(u.data(), struct_in.data(), 16);
      bool removed = false;
      {
        std::lock_guard<std::mutex> hold(g_lock);
        if (selector == 1) {
          if (c->routes.size() >= 256) return kIOReturnNoResources;
          c->routes.push_back(u);
          return kIOReturnSuccess;
        }
        const size_t before = c->routes.size();
        c->routes.erase(std::remove(c->routes.begin(), c->routes.end(), u), c->routes.end());
        removed = c->routes.size() != before;
      }
      if (removed) {
        std::lock_guard<std::mutex> sending(c->sending);
        forget(*c, u);
      }
      return kIOReturnSuccess;
    }
    case 3:
      if (in.empty() || in.size() > 6 || out.empty()) return kIOReturnBadArgument;
      out.resize(1);
      return send(*c, in, out);
    case 4: {
      out.clear();
      std::lock_guard<std::mutex> hold(g_lock);
      while (!c->kept.empty() &&
             enqueue(*c, c->kept.front().data(), static_cast<uint32_t>(c->kept.front().size())))
        c->kept.pop_front();
      return kIOReturnSuccess;
    }
    default:
      return kIOReturnBadArgument;
  }
}

void close(uint32_t conn) {
  Client* c;
  std::vector<Uuid> held;
  {
    std::lock_guard<std::mutex> hold(g_lock);
    c = client_of(conn);
    if (!c || c->gone) return;
    c->gone = true;
    for (const Uuid& u : c->routes)
      if (std::find(held.begin(), held.end(), u) == held.end()) held.push_back(u);
    c->routes.clear();
  }
  {
    std::lock_guard<std::mutex> sending(c->sending);
    for (const Uuid& u : held) forget(*c, u);
    if (c->block) iosurface::ram_block_free(c->block);
    c->block = 0, c->buffer = 0, c->forget = 0;
  }
  std::lock_guard<std::mutex> hold(g_lock);
  // The queue stays mapped (the process may still read it); the client record goes.
  g_clients.erase(conn);
  delete c;
}

}  // namespace idroid::vt
