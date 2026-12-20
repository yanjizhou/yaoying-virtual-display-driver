#pragma once

/**
 * 遥映（Yaoying）Windows IddCx 1.4 虚拟扩展屏驱动与桌面端共享 IOCTL 协议定义。
 * 驱动端（drivers/yaoying_idd）与桌面客户端（app/desktop/platform/windows/virtualdisplay_win.cpp）
 * 共用此头文件，确保设备接口 GUID、控制码及二进制结构体布局完全一致。
 */

#include <cstdint>

#if defined(_WIN32)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <initguid.h>
#include <winioctl.h>

// {8D41F2A7-9B24-4D62-A4F1-6C5E22D05959} — Yaoying IddCx Indirect Display Driver interface GUID
DEFINE_GUID(GUID_DEVINTERFACE_YAOYING_IDDCX,
            0x8d41f2a7, 0x9b24, 0x4d62, 0xa4, 0xf1, 0x6c, 0x5e, 0x22, 0xd0, 0x59, 0x59);

constexpr DWORD kIoctlYaoyingIddEnsureMonitor =
    CTL_CODE(FILE_DEVICE_VIDEO, 0x801, METHOD_BUFFERED, FILE_ANY_ACCESS);
constexpr DWORD kIoctlYaoyingIddRemoveMonitor =
    CTL_CODE(FILE_DEVICE_VIDEO, 0x802, METHOD_BUFFERED, FILE_ANY_ACCESS);
constexpr DWORD kIoctlYaoyingIddQueryStatus =
    CTL_CODE(FILE_DEVICE_VIDEO, 0x803, METHOD_BUFFERED, FILE_ANY_ACCESS);
#endif

constexpr uint32_t kYaoyingIddDriverVersion = 0x00010000u; // v1.0.0
constexpr uint32_t kYaoyingIddMaxMonitors = 4u;
constexpr uint32_t kYaoyingIddMinWidth = 640u;
constexpr uint32_t kYaoyingIddMaxWidth = 7680u;
constexpr uint32_t kYaoyingIddMinHeight = 480u;
constexpr uint32_t kYaoyingIddMaxHeight = 4320u;
constexpr uint32_t kYaoyingIddMinRefreshHz = 30u;
constexpr uint32_t kYaoyingIddMaxRefreshHz = 120u;

#pragma pack(push, 1)

struct YaoyingIddEnsureRequest {
    uint32_t width = 1920;
    uint32_t height = 1080;
    uint32_t refreshHz = 60;
    uint32_t scalePercent = 100;
};

struct YaoyingIddEnsureResponse {
    uint32_t monitorId = 0;
    uint32_t status = 0; // 0 = 成功，非 0 为错误码
};

struct YaoyingIddStatusResponse {
    uint32_t driverVersion = kYaoyingIddDriverVersion;
    uint32_t activeMonitorCount = 0;
    uint32_t maxMonitorCount = kYaoyingIddMaxMonitors;
    uint32_t reserved = 0;
};

#pragma pack(pop)

static_assert(sizeof(YaoyingIddEnsureRequest) == 16, "YaoyingIddEnsureRequest must be 16 bytes");
static_assert(sizeof(YaoyingIddEnsureResponse) == 8, "YaoyingIddEnsureResponse must be 8 bytes");
static_assert(sizeof(YaoyingIddStatusResponse) == 16, "YaoyingIddStatusResponse must be 16 bytes");
