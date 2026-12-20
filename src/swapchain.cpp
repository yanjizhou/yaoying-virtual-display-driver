#include "swapchain.h"

#include <avrt.h>

namespace yaoying::idd {

Direct3DDevice::Direct3DDevice(LUID adapterLuid)
    : adapterLuid_(adapterLuid)
{
}

HRESULT Direct3DDevice::init()
{
    HRESULT hr = CreateDXGIFactory2(0, IID_PPV_ARGS(&dxgiFactory_));
    if (FAILED(hr)) {
        return hr;
    }

    hr = dxgiFactory_->EnumAdapterByLuid(adapterLuid_, IID_PPV_ARGS(&adapter_));
    if (FAILED(hr)) {
        return hr;
    }

    static constexpr D3D_FEATURE_LEVEL kFeatureLevels[] = {
        D3D_FEATURE_LEVEL_11_1,
        D3D_FEATURE_LEVEL_11_0,
        D3D_FEATURE_LEVEL_10_1,
        D3D_FEATURE_LEVEL_10_0
    };

    hr = D3D11CreateDevice(adapter_.Get(),
                           D3D_DRIVER_TYPE_UNKNOWN,
                           nullptr,
                           D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                           kFeatureLevels,
                           ARRAYSIZE(kFeatureLevels),
                           D3D11_SDK_VERSION,
                           &d3dDevice_,
                           nullptr,
                           &d3dContext_);
    if (FAILED(hr)) {
        return hr;
    }

    return d3dDevice_.As(&dxgiDevice_);
}

SwapChainProcessor::SwapChainProcessor(IDDCX_SWAPCHAIN swapChain,
                                       std::shared_ptr<Direct3DDevice> device,
                                       HANDLE newFrameEvent)
    : swapChain_(swapChain),
      device_(std::move(device)),
      availableBufferEvent_(newFrameEvent)
{
    terminateEvent_ = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    if (terminateEvent_ != nullptr) {
        workerThread_ = CreateThread(nullptr, 0, &SwapChainProcessor::runThreadProc, this, 0, nullptr);
    }
}

SwapChainProcessor::~SwapChainProcessor()
{
    if (terminateEvent_ != nullptr) {
        SetEvent(terminateEvent_);
    }
    if (workerThread_ != nullptr) {
        WaitForSingleObject(workerThread_, 3000);
        CloseHandle(workerThread_);
        workerThread_ = nullptr;
    }
    if (terminateEvent_ != nullptr) {
        CloseHandle(terminateEvent_);
        terminateEvent_ = nullptr;
    }
}

DWORD CALLBACK SwapChainProcessor::runThreadProc(LPVOID param)
{
    auto *self = static_cast<SwapChainProcessor *>(param);
    if (!self) {
        return 0;
    }

    DWORD avTaskIndex = 0;
    HANDLE avTask = AvSetMmThreadCharacteristicsW(L"Distribution", &avTaskIndex);
    self->runCore();
    if (avTask != nullptr) {
        AvRevertMmThreadCharacteristics(avTask);
    }

    WdfObjectDelete(self->swapChain_);
    return 0;
}

void SwapChainProcessor::runCore()
{
    if (!device_ || !device_->dxgiDevice()) {
        return;
    }

    IDARG_IN_SWAPCHAINSETDEVICE setDevice{};
    setDevice.pDevice = device_->dxgiDevice();
    HRESULT hr = IddCxSwapChainSetDevice(swapChain_, &setDevice);
    if (FAILED(hr)) {
        return;
    }

    for (;;) {
        IDARG_OUT_RELEASEANDACQUIREBUFFER buffer{};
        hr = IddCxSwapChainReleaseAndAcquireBuffer(swapChain_, &buffer);

        if (hr == E_PENDING) {
            HANDLE waitHandles[2] = {availableBufferEvent_, terminateEvent_};
            const DWORD waitResult = WaitForMultipleObjects(2, waitHandles, FALSE, 100);
            if (waitResult == WAIT_OBJECT_0 || waitResult == WAIT_TIMEOUT) {
                continue;
            }
            break;
        }

        if (FAILED(hr)) {
            break;
        }

        // DWM 已将合成帧写入间接显示表面，立即确认完成以便 DXGI Desktop Duplication 低时延采集。
        hr = IddCxSwapChainFinishedProcessingFrame(swapChain_);
        if (FAILED(hr)) {
            break;
        }

        if (WaitForSingleObject(terminateEvent_, 0) == WAIT_OBJECT_0) {
            break;
        }
    }
}

} // namespace yaoying::idd
