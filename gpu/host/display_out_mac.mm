// SPDX-License-Identifier: GPL-3.0-or-later

// The Mac's display out (display_out.hpp): a CAMetalLayer in a Core Animation context of this
// process's, which the library draws the guest's presents into (rvg_macos_set_metal_layer) and
// the Mac app shows in its window by the context's ID (a CALayerHost). CAContext is QuartzCore's
// private class for a layer tree another process shows; its interface here is only what is used.
//
// The link is a Unix stream socket this process listens on, one app at a time, 16-byte packets:
//   to the app:   'IDCX' context ID, width, height   (once, at connect)
//                 'IDLV' live (1: the layer shows the guest's picture; 0: the app shows its own)
//   from the app: 'IDSH' showing (1: its window is on screen)
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>

#include <errno.h>
#include <poll.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#include <atomic>
#include <mutex>
#include <thread>

#include "display_out.hpp"

typedef uint32_t CGSConnectionID;
extern "C" CGSConnectionID CGSMainConnectionID(void);

@interface CAContext : NSObject
+ (instancetype)contextWithCGSConnection:(CGSConnectionID)connection options:(NSDictionary*)options;
@property(readonly) uint32_t contextId;
@property(strong) CALayer* layer;
@end

namespace {
constexpr uint32_t kContext = 0x49444358;  // 'IDCX'
constexpr uint32_t kLive = 0x49444c56;     // 'IDLV'
constexpr uint32_t kShowing = 0x49445348;  // 'IDSH'

bool send_packet(int fd, uint32_t a, uint32_t b, uint32_t c, uint32_t d) {
  const uint32_t words[4] = {a, b, c, d};
  return fd >= 0 && send(fd, words, sizeof words, 0) == static_cast<ssize_t>(sizeof words);
}
}  // namespace

struct DisplayOut::Impl {
  void (*say)(const char* fmt, ...);
  CAContext* context = nil;
  CAMetalLayer* layer = nil;
  int listener = -1;
  std::mutex lock;
  int app = -1;  // lock held
  std::atomic<bool> showing{false};
  bool live = false;  // lock held

  void serve() {
    for (;;) {
      const int fd = accept(listener, nullptr, nullptr);
      if (fd < 0) {
        if (errno == EINTR) continue;
        say("the display: accept: %s", strerror(errno));
        return;
      }
      int on = 1;
      setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
      {
        std::lock_guard<std::mutex> hold(lock);
        if (app >= 0) close(app);
        app = fd;
        send_packet(fd, kContext, context.contextId, static_cast<uint32_t>(layer.drawableSize.width),
                    static_cast<uint32_t>(layer.drawableSize.height));
        send_packet(fd, kLive, live, 0, 0);
      }
      say("the display: the app connected (context %u)", context.contextId);
      uint32_t words[4];
      for (;;) {
        size_t got = 0;
        while (got < sizeof words) {
          const ssize_t n = recv(fd, reinterpret_cast<char*>(words) + got, sizeof words - got, 0);
          if (n <= 0) break;
          got += static_cast<size_t>(n);
        }
        if (got < sizeof words) break;
        if (words[0] == kShowing) {
          const bool now = words[1] != 0;
          if (showing.exchange(now) != now) say("the display: the app %s", now ? "shows it" : "hides it");
        }
      }
      std::lock_guard<std::mutex> hold(lock);
      if (app == fd) {
        app = -1;
        showing.store(false);
        say("the display: the app is gone");
      }
      close(fd);
    }
  }
};

DisplayOut::DisplayOut(void (*say)(const char* fmt, ...)) : impl_(new Impl) { impl_->say = say; }

DisplayOut::~DisplayOut() = default;

bool DisplayOut::start(uint32_t width, uint32_t height, const std::string& socket_path) {
  Impl& d = *impl_;
  @autoreleasepool {
    d.context = [CAContext contextWithCGSConnection:CGSMainConnectionID() options:@{}];
    if (!d.context) {
      d.say("the display: no Core Animation context");
      return false;
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    d.layer = [CAMetalLayer layer];
    d.layer.anchorPoint = CGPointZero;
    d.layer.bounds = CGRectMake(0, 0, width, height);
    d.layer.contentsScale = 1;
    d.layer.drawableSize = CGSizeMake(width, height);
    d.context.layer = d.layer;
    [CATransaction commit];
    [CATransaction flush];
  }
  sockaddr_un addr = {};
  addr.sun_family = AF_UNIX;
  if (socket_path.size() >= sizeof addr.sun_path) return false;
  memcpy(addr.sun_path, socket_path.c_str(), socket_path.size() + 1);
  unlink(addr.sun_path);
  d.listener = socket(AF_UNIX, SOCK_STREAM, 0);
  if (d.listener < 0 || bind(d.listener, reinterpret_cast<sockaddr*>(&addr), sizeof addr) != 0 ||
      listen(d.listener, 2) != 0) {
    d.say("the display: cannot listen on %s: %s", addr.sun_path, strerror(errno));
    return false;
  }
  width_ = width;
  height_ = height;
  std::thread([&d] { d.serve(); }).detach();
  d.say("the display: context %u, %ux%u, app link %s", d.context.contextId, width, height, addr.sun_path);
  return true;
}

void* DisplayOut::window() const { return (__bridge void*)impl_->layer; }

bool DisplayOut::showing() { return impl_->showing.load(); }

void DisplayOut::note_presented() {}  // live is told by the copy notice (set_live)

void DisplayOut::set_live(bool live) {
  Impl& d = *impl_;
  std::lock_guard<std::mutex> hold(d.lock);
  if (d.live == live) return;
  d.live = live;
  send_packet(d.app, kLive, live, 0, 0);
}
