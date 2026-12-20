#pragma once

#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef IDDCX_VERSION_MAJOR
#define IDDCX_VERSION_MAJOR 1
#endif
#ifndef IDDCX_VERSION_MINOR
#define IDDCX_VERSION_MINOR 4
#endif
#ifndef IDDCX_MINIMUM_VERSION_REQUIRED
#define IDDCX_MINIMUM_VERSION_REQUIRED 4
#endif
#include <windows.h>
#include <bugcodes.h>
#include <wudfwdm.h>
#include <wdf.h>
#include <wingdi.h>
#include <d3d11_2.h>
#include <dxgi1_5.h>
#include <iddcx.h>
#include <wrl/client.h>

#include <memory>

namespace yaoying::idd {

/** 封装与渲染适配器绑定的 D3D11 设备，供 IddCx SwapChain 消费 DWM 合成帧。 */
class Direct3DDevice {
public:
    explicit Direct3DDevice(LUID adapterLuid);
    HRESULT init();

    IDXGIDevice *dxgiDevice() const { return dxgiDevice_.Get(); }

private:
    LUID adapterLuid_{};
    Microsoft::WRL::ComPtr<IDXGIFactory5> dxgiFactory_;
    Microsoft::WRL::ComPtr<IDXGIAdapter1> adapter_;
    Microsoft::WRL::ComPtr<ID3D11Device> d3dDevice_;
    Microsoft::WRL::ComPtr<ID3D11DeviceContext> d3dContext_;
    Microsoft::WRL::ComPtr<IDXGIDevice> dxgiDevice_;
};

/**
 * 独立线程驱动的 IddCx SwapChain 帧消费器：
 * 持续响应 DWM 提交的虚拟显示器画面并释放缓冲，保证 DXGI Desktop Duplication
 * 能以完整刷新率零阻塞采集虚拟扩展屏内容。
 */
class SwapChainProcessor {
public:
    SwapChainProcessor(IDDCX_SWAPCHAIN swapChain,
                       std::shared_ptr<Direct3DDevice> device,
                       HANDLE newFrameEvent);
    ~SwapChainProcessor();

    SwapChainProcessor(const SwapChainProcessor &) = delete;
    SwapChainProcessor &operator=(const SwapChainProcessor &) = delete;

private:
    static DWORD CALLBACK runThreadProc(LPVOID param);
    void runCore();

    IDDCX_SWAPCHAIN swapChain_ = nullptr;
    std::shared_ptr<Direct3DDevice> device_;
    HANDLE availableBufferEvent_ = nullptr;
    HANDLE terminateEvent_ = nullptr;
    HANDLE workerThread_ = nullptr;
};

} // namespace yaoying::idd
