#include "edid.h"

#include <algorithm>
#include <cstring>

namespace yaoying::idd {
namespace {

uint16_t encodeManufacturerId(char c1, char c2, char c3)
{
    const uint16_t b1 = static_cast<uint16_t>((c1 - 'A' + 1) & 0x1F);
    const uint16_t b2 = static_cast<uint16_t>((c2 - 'A' + 1) & 0x1F);
    const uint16_t b3 = static_cast<uint16_t>((c3 - 'A' + 1) & 0x1F);
    const uint16_t bigEndian = static_cast<uint16_t>((b1 << 10) | (b2 << 5) | b3);
    return bigEndian;
}

} // namespace

std::array<uint8_t, 128> buildVirtualMonitorEdid(uint32_t width,
                                                 uint32_t height,
                                                 uint32_t refreshHz,
                                                 uint32_t monitorIndex)
{
    std::array<uint8_t, 128> edid{};

    const uint32_t safeW = std::clamp(width, 640u, 4095u);
    const uint32_t safeH = std::clamp(height, 480u, 4095u);
    const uint32_t safeHz = std::clamp(refreshHz, 30u, 120u);

    // 1. EDID 固定 8 字节魔数头
    static constexpr uint8_t kHeader[8] = {0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00};
    std::memcpy(edid.data(), kHeader, sizeof(kHeader));

    // 2. 厂商 ID ("YYM" = Yaoying Mirror)、产品码、序列号、生产日期（2026 年第 1 周）
    const uint16_t mfg = encodeManufacturerId('Y', 'Y', 'M');
    edid[8] = static_cast<uint8_t>((mfg >> 8) & 0xFF);
    edid[9] = static_cast<uint8_t>(mfg & 0xFF);

    const uint16_t productCode = static_cast<uint16_t>(0x1000u + (monitorIndex & 0xFFu));
    edid[10] = static_cast<uint8_t>(productCode & 0xFF);
    edid[11] = static_cast<uint8_t>((productCode >> 8) & 0xFF);

    const uint32_t serial = 0x59590000u + monitorIndex;
    edid[12] = static_cast<uint8_t>(serial & 0xFF);
    edid[13] = static_cast<uint8_t>((serial >> 8) & 0xFF);
    edid[14] = static_cast<uint8_t>((serial >> 16) & 0xFF);
    edid[15] = static_cast<uint8_t>((serial >> 24) & 0xFF);

    edid[16] = 1;    // Week 1
    edid[17] = 36;   // Year = 1990 + 36 = 2026

    // 3. EDID 1.4
    edid[18] = 1;
    edid[19] = 4;

    // 4. 基本显示参数：数字输入、8-bit 色深、DisplayPort 接口
    edid[20] = 0xA5; // Digital, 8-bit, DisplayPort
    edid[21] = 31;   // 水平物理尺寸 (cm)
    edid[22] = 19;   // 垂直物理尺寸 (cm)
    edid[23] = 120;  // Gamma 2.20 ((2.20 * 100) - 100)
    edid[24] = 0x06; // RGB 4:4:4 + Preferred timing in DTD 1

    // 5. 标准 sRGB 色度坐标
    static constexpr uint8_t kSrgbChroma[10] = {
        0xEE, 0x91, 0xA3, 0x54, 0x4C, 0x99, 0x26, 0x0F, 0x50, 0x54
    };
    std::memcpy(edid.data() + 25, kSrgbChroma, sizeof(kSrgbChroma));

    // 6. Established Timings & Standard Timings (未使用的标准槽位填 0x01)
    edid[35] = 0x21; // 640x480@60, 800x600@60
    edid[36] = 0x08; // 1024x768@60
    edid[37] = 0x00;
    for (size_t i = 38; i < 54; ++i) {
        edid[i] = 0x01;
    }

    // 7. Descriptor 1 (offset 54..71): 首选分辨率的 Detailed Timing Descriptor (CVT-RB 风格消隐)
    const uint32_t hBlank = 160u;
    const uint32_t vBlank = 45u;
    const uint32_t hTotal = safeW + hBlank;
    const uint32_t vTotal = safeH + vBlank;
    const uint64_t pixelClockHz = static_cast<uint64_t>(hTotal) * vTotal * safeHz;
    const uint32_t pixelClock10kHz = static_cast<uint32_t>(
        std::clamp<uint64_t>(pixelClockHz / 10000ull, 1ull, 65535ull));

    uint8_t *dtd = edid.data() + 54;
    dtd[0] = static_cast<uint8_t>(pixelClock10kHz & 0xFF);
    dtd[1] = static_cast<uint8_t>((pixelClock10kHz >> 8) & 0xFF);
    dtd[2] = static_cast<uint8_t>(safeW & 0xFF);
    dtd[3] = static_cast<uint8_t>(hBlank & 0xFF);
    dtd[4] = static_cast<uint8_t>((((safeW >> 8) & 0x0F) << 4) | ((hBlank >> 8) & 0x0F));
    dtd[5] = static_cast<uint8_t>(safeH & 0xFF);
    dtd[6] = static_cast<uint8_t>(vBlank & 0xFF);
    dtd[7] = static_cast<uint8_t>((((safeH >> 8) & 0x0F) << 4) | ((vBlank >> 8) & 0x0F));
    dtd[8] = 48;  // H front porch
    dtd[9] = 32;  // H sync width
    dtd[10] = 0x35; // V front porch = 3, V sync width = 5
    dtd[11] = 0x00;
    dtd[12] = 0x36; // H image size mm LSB (310 mm = 0x136)
    dtd[13] = 0xBE; // V image size mm LSB (190 mm = 0x0BE)
    dtd[14] = 0x10; // H/V image size MSB
    dtd[15] = 0x00;
    dtd[16] = 0x00;
    dtd[17] = 0x1E; // Non-interlaced, digital separate sync (+H, +V)

    // 8. Descriptor 2 (offset 72..89): Monitor Range Limits (0xFD)
    uint8_t *range = edid.data() + 72;
    range[3] = 0xFD;
    range[5] = 30;  // Min V rate Hz
    range[6] = 120; // Max V rate Hz
    range[7] = 30;  // Min H rate kHz
    range[8] = 255; // Max H rate kHz
    range[9] = 60;  // Max pixel clock 600 MHz (60 * 10 MHz)
    range[10] = 0x00;
    range[11] = 0x0A;
    for (size_t i = 12; i < 18; ++i) {
        range[i] = 0x20;
    }

    // 9. Descriptor 3 (offset 90..107): Display Product Name (0xFC)
    uint8_t *nameDesc = edid.data() + 90;
    nameDesc[3] = 0xFC;
    static constexpr char kName[] = "Yaoying Virt\n";
    std::memcpy(nameDesc + 5, kName, sizeof(kName) - 1);

    // 10. Descriptor 4 (offset 108..125): Dummy Descriptor (0x10)
    edid[111] = 0x10;

    // 11. 无扩展块，计算 EDID 校验和（前 128 字节累加和 mod 256 == 0）
    edid[126] = 0x00;
    uint32_t sum = 0;
    for (size_t i = 0; i < 127; ++i) {
        sum += edid[i];
    }
    edid[127] = static_cast<uint8_t>((256u - (sum & 0xFFu)) & 0xFFu);
    return edid;
}

} // namespace yaoying::idd
