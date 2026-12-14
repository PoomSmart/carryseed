// SPDX-License-Identifier: GPL-3.0-or-later
// AppleVideoToolboxParavirtualizationDriver's user client (kernel/vt.cpp): iOS's VideoToolbox in
// a process that finds the service counts itself as a guest's and sends its host side `vtpv`
// messages through it, which the GPU's host gives its own VideoToolbox (reims-vgpu's paravirtual
// codecs), the Mac's hardware encoder among them.
#pragma once
#include <cstdint>
#include <string>
#include <vector>

namespace idroid::vt {

inline constexpr const char* kServiceClass = "AppleVideoToolboxParavirtualizationDriver";

// Whether the service is published: the GPU's host took the messages.
bool offered();

// The connection `conn` (iokit.cpp's index) opened, its notification port set (type 0, once),
// one of its methods, and its close.
int32_t open(uint32_t conn);
int32_t set_port(uint32_t conn, uint32_t type, uint32_t port);
int32_t method(uint32_t conn, uint32_t selector, const std::vector<uint64_t>& in, const std::string& struct_in,
               std::vector<uint64_t>& out);
void close(uint32_t conn);

}  // namespace idroid::vt
