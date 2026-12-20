#pragma once

#include <array>
#include <cstdint>

namespace yaoying::idd {

/**
 * 动态生成符合 VESA EDID 1.4 规范的 128 字节监视器描述块。
 * 将首选分辨率与刷新率写入 Detailed Timing Descriptor #1，并自动计算校验和。
 */
std::array<uint8_t, 128> buildVirtualMonitorEdid(uint32_t width,
                                                 uint32_t height,
                                                 uint32_t refreshHz,
                                                 uint32_t monitorIndex);

} // namespace yaoying::idd
