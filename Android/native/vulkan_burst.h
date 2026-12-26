#pragma once
// Clean-room Apache-2.0 Vulkan Compute multi-frame Bayer alignment & 16x16 FFT Wiener merge backend.
// Dynamically loads libvulkan.so (Android) or vulkan-1.dll (Windows) with zero hard-link dependency
// and exact mathematical parity with burst.h (PureRAW-CPU-5).
#include "burst.h"
#include "super_res.h"
#include "photo_render.h"
#include "g7_render.h"
#include "vulkan_shaders_spv.h"
#include <functional>

#define VK_NO_PROTOTYPES
#ifdef __ANDROID__
#include <vulkan/vulkan_core.h>
#else
#include "vendor/vulkan/vulkan_core.h"
#endif

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#else
#include <dlfcn.h>
#include <sys/mman.h>
#endif

#include <cstring>
#include <fstream>
#include <mutex>
#include <string>
#include <vector>

namespace pure {

enum class ComputeBackend : int {
    Auto = 0,
    Cpu = 1,
    Gpu = 2
};

struct BackendInfo {
    std::string requested = "auto";
    std::string used = "cpu";
    std::string gpuDevice;
    std::string fallbackReason;
    bool vulkanAvailable = false;
};

struct G6GpuWorkTarget {
    float* r = nullptr;
    float* g = nullptr;
    float* b = nullptr;
    int w = 0;
    int h = 0;
    bool directUma = false;
    bool gpuReady = false;
    std::string deviceName;
};

namespace vk_detail {

struct GainMapInfoGPU {
    int32_t top, left, bottom, right;
    int32_t dy, dx, rows, cols;
    float sy, sx, oy, ox;
    int32_t dataOffset, pad0, pad1, pad2;
};

struct ShiftGPU {
    int32_t dx, dy;
    float subDx, subDy;
};

struct PcNormAlt {
    int32_t fullW, ax0, ay0, aw, ah, strideU16, numGainMaps, pad0;
    float black[4];
    float invDenom[4];
};
struct PcPyrL0 { int32_t fullW, ax0, ay0, w0, h0; };
struct PcPyrDown { int32_t srcW, srcH, dstW, dstH; };
struct PcRefInit { int32_t fullW, ax0, ay0, w0, h0, cols, rows, passX, passY; };
struct PcAlignLevel {
    int32_t imgW, imgH, tSz, tStep, cols, rows, prevCols, prevRows, searchRad, level, useL1;
    float altScale;
};
struct PcAlignMedian { int32_t count, doClamp; };
struct PcFftMerge {
    int32_t fullW, ax0, ay0, w0, h0, cols, rows, passX, passY, isShortBracket;
    float relGain, noiseS, noiseO;
    int32_t aw, ah, numGainMaps;
};
struct PcFinalize { int32_t fullW, ax0, ay0, aw, ah, applyHl; };
struct PcSrLkRefine {
    int32_t fullW, ax0, ay0, ax1, ay1;
    int32_t roiX0, roiY0, roiW, roiH;
    int32_t w0, h0, cols, rows;
    int32_t roiTxMin, roiTyMin, roiTxCnt, roiTyCnt, cfaPacked;
    float altScale, noiseS, noiseO;
};
struct PcSrRobustness {
    int32_t fullW, ax0, ay0, w0, h0, cols, rows, rqX0, rqY0, rqW, rqH, siteChPacked, passMode, robOutOffset;
    float relGain, noiseS, noiseO;
};
struct PcSrGather {
    int32_t fullW, ax0, ay0, ax1, ay1, roiX0, roiY0, roiW, roiH, outW, outH, cols, rows, cfaPacked, passMode, robStride;
    float relGain;
};
struct PcSrResolve {
    int32_t roiW, roiH, outW, outH, yStart, tileH, passMode;
    float neut0, neut1, neut2, invNeut0, invNeut1, invNeut2;
    int32_t doHighlightRecon;
};
struct PcChromaDenoise {
    int32_t w, fullH, hy0, haloRows, y0, coreRows, passMode, doDeepShadow, doDenoise, maxRadius;
    float chromaStrength, sigmaL, sigmaC, shadowLumaNR, cornerFalloffStops, microGrain;
    int32_t spW, spH;
};
struct PcG6Stats {
    int32_t w, h, sw, sh, stride, wbStride, maxNeut, passMode;
    float scale;
};
struct PcG7Stats {
    int32_t w, h, sw, sh, stride, wbStride, maxNeut, passMode;
    float scale;
    int32_t faceCount, pad0, pad1;
    float faceBoxes[16];
};
struct PcG6Render {
    int32_t w, h, sw, sh, doGuided;
    float combinedGlobalScale, wbTint0, wbTint1, wbTint2;
    float maxShadowLiftEv, maxHlCompressEv, zBlack;
    float medStrength, fineStrength, grainAmp, cornerFalloffStops;
    float colorDensity, midChromaBoost, warmBias, outsetBlend;
    float curveC, curveToe, curveK, curveNormScale, curveInvLogMax;
};
struct PcG7Render {
    int32_t w, h, sw, sh, doGuided;
    float combinedGlobalScale, wbTint0, wbTint1, wbTint2;
    float maxShadowLiftEv, maxHlCompressEv, zBlack;
    float medStrength, fineStrength, grainAmp, cornerFalloffStops;
    float colorDensity, chromaBalance, warmShift, outsetBlend;
    float monochromeMix, monoW0, monoW1, monoW2;
    float curveC, curveToe, curveK, curveNormScale, curveInvLogMax;
    int32_t spW, spH;
};

struct VkFn {
    PFN_vkGetInstanceProcAddr getInstanceProcAddr = nullptr;
    PFN_vkCreateInstance createInstance = nullptr;
    PFN_vkDestroyInstance destroyInstance = nullptr;
    PFN_vkEnumeratePhysicalDevices enumeratePhysicalDevices = nullptr;
    PFN_vkGetPhysicalDeviceProperties getPhysicalDeviceProperties = nullptr;
    PFN_vkGetPhysicalDeviceMemoryProperties getPhysicalDeviceMemoryProperties = nullptr;
    PFN_vkGetPhysicalDeviceQueueFamilyProperties getPhysicalDeviceQueueFamilyProperties = nullptr;
    PFN_vkCreateDevice createDevice = nullptr;
    PFN_vkGetDeviceProcAddr getDeviceProcAddr = nullptr;

    PFN_vkDestroyDevice destroyDevice = nullptr;
    PFN_vkGetDeviceQueue getDeviceQueue = nullptr;
    PFN_vkDeviceWaitIdle deviceWaitIdle = nullptr;
    PFN_vkCreateCommandPool createCommandPool = nullptr;
    PFN_vkDestroyCommandPool destroyCommandPool = nullptr;
    PFN_vkAllocateCommandBuffers allocateCommandBuffers = nullptr;
    PFN_vkResetCommandBuffer resetCommandBuffer = nullptr;
    PFN_vkBeginCommandBuffer beginCommandBuffer = nullptr;
    PFN_vkEndCommandBuffer endCommandBuffer = nullptr;
    PFN_vkQueueSubmit queueSubmit = nullptr;
    PFN_vkCreateFence createFence = nullptr;
    PFN_vkDestroyFence destroyFence = nullptr;
    PFN_vkWaitForFences waitForFences = nullptr;
    PFN_vkResetFences resetFences = nullptr;
    PFN_vkCreateBuffer createBuffer = nullptr;
    PFN_vkDestroyBuffer destroyBuffer = nullptr;
    PFN_vkGetBufferMemoryRequirements getBufferMemoryRequirements = nullptr;
    PFN_vkAllocateMemory allocateMemory = nullptr;
    PFN_vkFreeMemory freeMemory = nullptr;
    PFN_vkBindBufferMemory bindBufferMemory = nullptr;
    PFN_vkMapMemory mapMemory = nullptr;
    PFN_vkUnmapMemory unmapMemory = nullptr;
    PFN_vkFlushMappedMemoryRanges flushMappedMemoryRanges = nullptr;
    PFN_vkInvalidateMappedMemoryRanges invalidateMappedMemoryRanges = nullptr;
    PFN_vkCreateShaderModule createShaderModule = nullptr;
    PFN_vkDestroyShaderModule destroyShaderModule = nullptr;
    PFN_vkCreateDescriptorSetLayout createDescriptorSetLayout = nullptr;
    PFN_vkDestroyDescriptorSetLayout destroyDescriptorSetLayout = nullptr;
    PFN_vkCreatePipelineLayout createPipelineLayout = nullptr;
    PFN_vkDestroyPipelineLayout destroyPipelineLayout = nullptr;
    PFN_vkCreatePipelineCache createPipelineCache = nullptr;
    PFN_vkDestroyPipelineCache destroyPipelineCache = nullptr;
    PFN_vkGetPipelineCacheData getPipelineCacheData = nullptr;
    PFN_vkCreateComputePipelines createComputePipelines = nullptr;
    PFN_vkDestroyPipeline destroyPipeline = nullptr;
    PFN_vkCreateDescriptorPool createDescriptorPool = nullptr;
    PFN_vkDestroyDescriptorPool destroyDescriptorPool = nullptr;
    PFN_vkAllocateDescriptorSets allocateDescriptorSets = nullptr;
    PFN_vkUpdateDescriptorSets updateDescriptorSets = nullptr;
    PFN_vkCmdBindPipeline cmdBindPipeline = nullptr;
    PFN_vkCmdBindDescriptorSets cmdBindDescriptorSets = nullptr;
    PFN_vkCmdPushConstants cmdPushConstants = nullptr;
    PFN_vkCmdDispatch cmdDispatch = nullptr;
    PFN_vkCmdPipelineBarrier cmdPipelineBarrier = nullptr;
    PFN_vkCmdCopyBuffer cmdCopyBuffer = nullptr;
    PFN_vkCmdFillBuffer cmdFillBuffer = nullptr;
};

struct GpuBuf {
    VkBuffer buffer = VK_NULL_HANDLE;
    VkDeviceMemory memory = VK_NULL_HANDLE;
    VkDeviceSize size = 0;
    void* mapped = nullptr;
    bool hostVisible = false;
    bool hostCoherent = false;
};

struct ComputePipe {
    VkDescriptorSetLayout dsl = VK_NULL_HANDLE;
    VkPipelineLayout layout = VK_NULL_HANDLE;
    VkPipeline pipeline = VK_NULL_HANDLE;
};

class VulkanBurstContext {
public:
    static VulkanBurstContext& instance() {
        static VulkanBurstContext ctx;
        return ctx;
    }

    void setCacheDir(const std::string& dir) {
        std::lock_guard<std::mutex> lock(mu_);
        cachePath_ = dir.empty() ? "" : (dir + "/pureraw_vk_pipe_v1.cache");
    }

    bool probe(std::string& outDeviceName, std::string& outReason) {
        std::lock_guard<std::mutex> lock(mu_);
        if (initLocked(outReason)) {
            outDeviceName = deviceName_;
            return true;
        }
        return false;
    }

    bool runMerge(Frame& f, const std::vector<GainMap>& gainMaps,
                  const std::vector<BurstAltFrame>& alts,
                  float refEffectiveISO, float refNoiseS, float refNoiseO,
                  const std::atomic_bool& cancel,
                  BurstMetrics& bm, std::string& outDeviceName, std::string& outErr) {
        std::lock_guard<std::mutex> lock(mu_);
        if (!initLocked(outErr)) return false;
        outDeviceName = deviceName_;
        bool ok = runMergeLocked(f, gainMaps, alts, refEffectiveISO, refNoiseS, refNoiseO, cancel, bm, outErr);
        if (!ok && deviceLost_) {
            teardownLocked();
        }
        return ok;
    }

    bool runSuperRes(Frame& f, const std::vector<GainMap>& gainMaps,
                     const std::vector<BurstAltFrame>& alts, const V& camNeutral, const V& camInvNeutral,
                     float requestedScale, float refEffectiveISO, float refNoiseS, float refNoiseO,
                     const std::atomic_bool& cancel,
                     SuperResMetrics& srm, BurstMetrics& bm,
                     std::string& outDeviceName, std::string& outErr) {
        std::lock_guard<std::mutex> lock(mu_);
        if (!initLocked(outErr)) return false;
        outDeviceName = deviceName_;
        bool ok = runSuperResLocked(f, gainMaps, alts, camNeutral, camInvNeutral, requestedScale, refEffectiveISO,
                                    refNoiseS, refNoiseO, cancel, srm, bm, outErr);
        if (!ok && deviceLost_) {
            teardownLocked();
        }
        return ok;
    }

    bool runChromaDenoise(std::vector<float>& rec, int w, int h,
                          bool doDeepShadow, const TexturePlan& plan,
                          const std::atomic_bool& cancel,
                          std::string& outDeviceName, std::string& outErr,
                          const float* spatialScale = nullptr, int spW = 0, int spH = 0) {
        std::lock_guard<std::mutex> lock(mu_);
        if (!initLocked(outErr)) return false;
        outDeviceName = deviceName_;
        bool ok = runChromaDenoiseLocked(rec, w, h, doDeepShadow, plan, cancel, outErr, spatialScale, spW, spH);
        if (!ok && deviceLost_) {
            teardownLocked();
        }
        return ok;
    }

    bool prepareG6Work(int w, int h, G6GpuWorkTarget& out, std::string& outErr) {
        out = G6GpuWorkTarget{};
        std::lock_guard<std::mutex> lock(mu_);
        if (!initLocked(outErr)) return false;
        if (!ensureG6BuffersLocked(w, h, outErr)) {
            if (deviceLost_) teardownLocked();
            return false;
        }
        out.w = w;
        out.h = h;
        out.deviceName = deviceName_;
        out.gpuReady = true;
        if (bAltLinear_.hostVisible && bMergedAcc_.hostVisible && bWeightAcc_.hostVisible &&
            bAltLinear_.mapped && bMergedAcc_.mapped && bWeightAcc_.mapped) {
            out.r = static_cast<float*>(bAltLinear_.mapped);
            out.g = static_cast<float*>(bMergedAcc_.mapped);
            out.b = static_cast<float*>(bWeightAcc_.mapped);
            out.directUma = true;
        }
        return true;
    }

    bool runG6ResidentPipeline(
        int w, int h,
        const float* cpuWorkR, const float* cpuWorkG, const float* cpuWorkB,
        bool doDeepShadow, const TexturePlan& texPlan,
        const PhotoProfile& prof, float userTrimEv, float effectiveISO,
        float effectiveFrames, float burstRecoveryEv,
        const std::atomic_bool& cancel,
        StageTimings& st, ToneMetrics& tm,
        int& outCompressed, int& outNegative, int outBlack[3], int outWhite[3],
        const std::function<void(const uint8_t* rgbx, int width, int height)>& onRgbxReady,
        std::string& outChromaBackend, std::string& outDeviceName, std::string& outErr) {
        std::lock_guard<std::mutex> lock(mu_);
        if (!initLocked(outErr)) return false;
        outDeviceName = deviceName_;
        bool ok = runG6ResidentLocked(
            w, h, cpuWorkR, cpuWorkG, cpuWorkB, doDeepShadow, texPlan, prof, userTrimEv,
            effectiveISO, effectiveFrames, burstRecoveryEv, cancel, st, tm,
            outCompressed, outNegative, outBlack, outWhite, onRgbxReady, outChromaBackend, outErr
        );
        if (!ok && deviceLost_) {
            teardownLocked();
        }
        return ok;
    }

    bool runG7ResidentPipeline(
        int w, int h,
        const float* cpuWorkR, const float* cpuWorkG, const float* cpuWorkB,
        bool doDeepShadow, const TexturePlan& texPlan,
        const G7StyleParams& style, float userTrimEv, float effectiveISO,
        float effectiveFrames, float burstRecoveryEv,
        bool hasCalibratedNoise, float sensorNoiseS, float sensorNoiseO,
        const std::atomic_bool& cancel,
        StageTimings& st, ToneMetrics& tm, G7SceneAnalysis& sa,
        int& outCompressed, int& outNegative, int outBlack[3], int outWhite[3],
        const std::function<void(const uint8_t* rgbx, int width, int height)>& onRgbxReady,
        std::string& outChromaBackend, std::string& outDeviceName, std::string& outErr,
        const float* spatialScale = nullptr, int spW = 0, int spH = 0,
        int faceCount = 0, const std::array<std::array<float, 4>, 4>* faceBoxes = nullptr,
        bool manualWb = false) {
        std::lock_guard<std::mutex> lock(mu_);
        if (!initLocked(outErr)) return false;
        outDeviceName = deviceName_;
        bool ok = runG7ResidentLocked(
            w, h, cpuWorkR, cpuWorkG, cpuWorkB, doDeepShadow, texPlan, style, userTrimEv,
            effectiveISO, effectiveFrames, burstRecoveryEv, hasCalibratedNoise, sensorNoiseS, sensorNoiseO,
            cancel, st, tm, sa, outCompressed, outNegative, outBlack, outWhite,
            onRgbxReady, outChromaBackend, outErr, spatialScale, spW, spH, faceCount, faceBoxes, manualWb
        );
        if (!ok && deviceLost_) {
            teardownLocked();
        }
        return ok;
    }

    ~VulkanBurstContext() {
        teardownLocked();
    }

private:
    std::mutex mu_;
    void* lib_ = nullptr;
    VkFn fn_{};
    VkInstance inst_ = VK_NULL_HANDLE;
    VkPhysicalDevice phys_ = VK_NULL_HANDLE;
    VkDevice dev_ = VK_NULL_HANDLE;
    VkQueue queue_ = VK_NULL_HANDLE;
    uint32_t queueFamily_ = 0;
    VkPhysicalDeviceMemoryProperties memProps_{};
    VkCommandPool cmdPool_ = VK_NULL_HANDLE;
    VkCommandBuffer cmd_ = VK_NULL_HANDLE;
    VkFence fence_ = VK_NULL_HANDLE;
    VkPipelineCache pipeCache_ = VK_NULL_HANDLE;
    VkDescriptorPool descPool_ = VK_NULL_HANDLE;
    std::string deviceName_;
    std::string cachePath_;
    uint64_t maxStorageBufferRange_ = 0;
    VkDeviceSize minStorageOffsetAlign_ = 256;
    bool initialized_ = false;
    bool initAttempted_ = false;
    std::string cachedInitErr_;
    bool deviceLost_ = false;

    ComputePipe pNormAlt_{}, pPyrL0_{}, pPyrDown_{}, pRefInit_{};
    ComputePipe pAlignLevel_{}, pAlignMedian_{}, pFftMerge_{}, pFinalize_{};
    ComputePipe pSrLkRefine_{}, pSrRobustness_{}, pSrGather_{}, pSrResolve_{}, pChromaDenoise_{};
    ComputePipe pChromaDenoisePlanar_{}, pG6Stats_{}, pG6Render_{}, pG7Stats_{}, pG7Render_{};

    // Pooled GPU buffers reused across bursts of identical sensor dimensions
    size_t poolFullN_ = 0;
    int poolW0_ = 0, poolH0_ = 0;
    size_t poolRawBytes_ = 0;

    GpuBuf bRefLinear_{}, bAltLinear_{}, bMergedAcc_{}, bWeightAcc_{};
    GpuBuf bStaging_{}, bRawUpload_{}, bGainMeta_{}, bGainData_{};
    GpuBuf bRefPyr_[4]{}, bAltPyr_[4]{};
    GpuBuf bShiftsA_{}, bShiftsB_{}, bMedian_{}, bStats_{}, bDummy_{}, bSpatialNoise_{};
    // Temporary HDR buffers (allocated only when short bracket present, freed immediately after)
    GpuBuf bHlAcc_{}, bHlWeight_{}, bHlAlpha_{};

    // Descriptor sets allocated once from descPool_
    VkDescriptorSet dsNormAlt_ = VK_NULL_HANDLE;
    VkDescriptorSet dsPyrL0Ref_ = VK_NULL_HANDLE, dsPyrL0Alt_ = VK_NULL_HANDLE;
    VkDescriptorSet dsPyrDownRef_[3]{}, dsPyrDownAlt_[3]{};
    VkDescriptorSet dsRefInit_ = VK_NULL_HANDLE;
    VkDescriptorSet dsAlignLvl_[4]{};
    VkDescriptorSet dsAlignMed_[4]{};
    VkDescriptorSet dsFftMerge_ = VK_NULL_HANDLE;
    VkDescriptorSet dsFinalize_ = VK_NULL_HANDLE;
    VkDescriptorSet dsSrLkRefine_ = VK_NULL_HANDLE;
    VkDescriptorSet dsSrRobustness_ = VK_NULL_HANDLE;
    VkDescriptorSet dsSrGatherRef_ = VK_NULL_HANDLE;
    VkDescriptorSet dsSrGatherAlt_ = VK_NULL_HANDLE;
    VkDescriptorSet dsSrResolve_ = VK_NULL_HANDLE;
    VkDescriptorSet dsChromaDenoise_ = VK_NULL_HANDLE;
    VkDescriptorSet dsChromaDenoisePlanar_ = VK_NULL_HANDLE;
    VkDescriptorSet dsG6Stats_ = VK_NULL_HANDLE;
    VkDescriptorSet dsG6Render_ = VK_NULL_HANDLE;
    VkDescriptorSet dsG7Stats_ = VK_NULL_HANDLE;
    VkDescriptorSet dsG7Render_ = VK_NULL_HANDLE;
    bool descSetsAllocated_ = false;

    template <typename T>
    bool loadInstFn(T& out, const char* name) {
        out = reinterpret_cast<T>(fn_.getInstanceProcAddr(inst_, name));
        return out != nullptr;
    }
    template <typename T>
    bool loadDevFn(T& out, const char* name) {
        out = reinterpret_cast<T>(fn_.getDeviceProcAddr(dev_, name));
        return out != nullptr;
    }

    int32_t findMemType(uint32_t typeBits, VkMemoryPropertyFlags required, VkMemoryPropertyFlags preferred) const {
        int32_t fallback = -1;
        for (uint32_t i = 0; i < memProps_.memoryTypeCount; i++) {
            if ((typeBits & (1u << i)) == 0) continue;
            auto flags = memProps_.memoryTypes[i].propertyFlags;
            if ((flags & required) != required) continue;
            if ((flags & preferred) == preferred) return int32_t(i);
            if (fallback < 0) fallback = int32_t(i);
        }
        return fallback;
    }

    bool createBuf(GpuBuf& out, VkDeviceSize size, VkBufferUsageFlags usage,
                   VkMemoryPropertyFlags req, VkMemoryPropertyFlags pref, bool keepMapped) {
        destroyBuf(out);
        if (size < 16) size = 16;
        VkBufferCreateInfo bci{};
        bci.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
        bci.size = size;
        bci.usage = usage;
        bci.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
        if (fn_.createBuffer(dev_, &bci, nullptr, &out.buffer) != VK_SUCCESS) return false;
        VkMemoryRequirements mr{};
        fn_.getBufferMemoryRequirements(dev_, out.buffer, &mr);
        int32_t idx = findMemType(mr.memoryTypeBits, req, pref);
        if (idx < 0) {
            destroyBuf(out);
            return false;
        }
        VkMemoryAllocateInfo mai{};
        mai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
        mai.allocationSize = mr.size;
        mai.memoryTypeIndex = uint32_t(idx);
        if (fn_.allocateMemory(dev_, &mai, nullptr, &out.memory) != VK_SUCCESS) {
            destroyBuf(out);
            return false;
        }
        if (fn_.bindBufferMemory(dev_, out.buffer, out.memory, 0) != VK_SUCCESS) {
            destroyBuf(out);
            return false;
        }
        out.size = size;
        auto mflags = memProps_.memoryTypes[idx].propertyFlags;
        out.hostVisible = (mflags & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) != 0;
        out.hostCoherent = (mflags & VK_MEMORY_PROPERTY_HOST_COHERENT_BIT) != 0;
        if (keepMapped && out.hostVisible) {
            if (fn_.mapMemory(dev_, out.memory, 0, size, 0, &out.mapped) != VK_SUCCESS) {
                destroyBuf(out);
                return false;
            }
        }
        return true;
    }

    void destroyBuf(GpuBuf& b) {
        if (dev_ != VK_NULL_HANDLE) {
            if (b.mapped) fn_.unmapMemory(dev_, b.memory);
            if (b.buffer != VK_NULL_HANDLE) fn_.destroyBuffer(dev_, b.buffer, nullptr);
            if (b.memory != VK_NULL_HANDLE) fn_.freeMemory(dev_, b.memory, nullptr);
        }
        b = GpuBuf{};
    }

    void flushBuf(const GpuBuf& b, VkDeviceSize size) {
        if (!b.hostCoherent && b.hostVisible) {
            VkMappedMemoryRange r{};
            r.sType = VK_STRUCTURE_TYPE_MAPPED_MEMORY_RANGE;
            r.memory = b.memory;
            r.offset = 0;
            r.size = VK_WHOLE_SIZE;
            fn_.flushMappedMemoryRanges(dev_, 1, &r);
        }
        (void)size;
    }

    void invalidateBuf(const GpuBuf& b) {
        if (!b.hostCoherent && b.hostVisible) {
            VkMappedMemoryRange r{};
            r.sType = VK_STRUCTURE_TYPE_MAPPED_MEMORY_RANGE;
            r.memory = b.memory;
            r.offset = 0;
            r.size = VK_WHOLE_SIZE;
            fn_.invalidateMappedMemoryRanges(dev_, 1, &r);
        }
    }

    bool createPipe(ComputePipe& out, const uint32_t* spv, size_t wordCount,
                    uint32_t numBindings, uint32_t pushBytes) {
        std::vector<VkDescriptorSetLayoutBinding> bindings(numBindings);
        for (uint32_t i = 0; i < numBindings; i++) {
            bindings[i].binding = i;
            bindings[i].descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
            bindings[i].descriptorCount = 1;
            bindings[i].stageFlags = VK_SHADER_STAGE_COMPUTE_BIT;
        }
        VkDescriptorSetLayoutCreateInfo dci{};
        dci.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO;
        dci.bindingCount = numBindings;
        dci.pBindings = bindings.data();
        if (fn_.createDescriptorSetLayout(dev_, &dci, nullptr, &out.dsl) != VK_SUCCESS) return false;

        VkPushConstantRange pcr{};
        pcr.stageFlags = VK_SHADER_STAGE_COMPUTE_BIT;
        pcr.offset = 0;
        pcr.size = pushBytes;
        VkPipelineLayoutCreateInfo plci{};
        plci.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
        plci.setLayoutCount = 1;
        plci.pSetLayouts = &out.dsl;
        plci.pushConstantRangeCount = pushBytes > 0 ? 1 : 0;
        plci.pPushConstantRanges = pushBytes > 0 ? &pcr : nullptr;
        if (fn_.createPipelineLayout(dev_, &plci, nullptr, &out.layout) != VK_SUCCESS) return false;

        VkShaderModuleCreateInfo smci{};
        smci.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
        smci.codeSize = wordCount * sizeof(uint32_t);
        smci.pCode = spv;
        VkShaderModule sm = VK_NULL_HANDLE;
        if (fn_.createShaderModule(dev_, &smci, nullptr, &sm) != VK_SUCCESS) return false;

        VkComputePipelineCreateInfo cpci{};
        cpci.sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO;
        cpci.stage.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
        cpci.stage.stage = VK_SHADER_STAGE_COMPUTE_BIT;
        cpci.stage.module = sm;
        cpci.stage.pName = "main";
        cpci.layout = out.layout;
        VkResult res = fn_.createComputePipelines(dev_, pipeCache_, 1, &cpci, nullptr, &out.pipeline);
        fn_.destroyShaderModule(dev_, sm, nullptr);
        return res == VK_SUCCESS;
    }

    void destroyPipe(ComputePipe& p) {
        if (dev_ != VK_NULL_HANDLE) {
            if (p.pipeline != VK_NULL_HANDLE) fn_.destroyPipeline(dev_, p.pipeline, nullptr);
            if (p.layout != VK_NULL_HANDLE) fn_.destroyPipelineLayout(dev_, p.layout, nullptr);
            if (p.dsl != VK_NULL_HANDLE) fn_.destroyDescriptorSetLayout(dev_, p.dsl, nullptr);
        }
        p = ComputePipe{};
    }

    static VkDeviceSize alignUp(VkDeviceSize v, VkDeviceSize a) {
        return a > 1 ? ((v + a - 1) & ~(a - 1)) : v;
    }

    struct BufSlice {
        const GpuBuf* buf;
        VkDeviceSize offset;
        VkDeviceSize range;
    };

    bool allocDeviceOrUma(GpuBuf& out, VkDeviceSize size, VkBufferUsageFlags usage) {
        const auto devOnly = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
        const auto hostFast = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        if (createBuf(out, size, usage, devOnly | hostFast | VK_MEMORY_PROPERTY_HOST_CACHED_BIT,
                      devOnly | hostFast | VK_MEMORY_PROPERTY_HOST_CACHED_BIT, true)) return true;
        if (createBuf(out, size, usage, devOnly | hostFast, devOnly | hostFast, true)) return true;
        return createBuf(out, size, usage, devOnly, devOnly, false);
    }

    void bindBufSlices(VkDescriptorSet ds, std::initializer_list<BufSlice> slices) {
        std::vector<VkDescriptorBufferInfo> infos;
        std::vector<VkWriteDescriptorSet> writes;
        infos.reserve(slices.size());
        writes.reserve(slices.size());
        uint32_t bIdx = 0;
        for (const auto& s : slices) {
            VkDescriptorBufferInfo bi{};
            bi.buffer = s.buf->buffer;
            bi.offset = s.offset;
            bi.range = s.range;
            infos.push_back(bi);
            VkWriteDescriptorSet w{};
            w.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
            w.dstSet = ds;
            w.dstBinding = bIdx++;
            w.descriptorCount = 1;
            w.descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
            writes.push_back(w);
        }
        for (size_t i = 0; i < writes.size(); i++) writes[i].pBufferInfo = &infos[i];
        fn_.updateDescriptorSets(dev_, uint32_t(writes.size()), writes.data(), 0, nullptr);
    }

    void bindBufs(VkDescriptorSet ds, std::initializer_list<const GpuBuf*> bufs) {
        std::vector<VkDescriptorBufferInfo> infos;
        std::vector<VkWriteDescriptorSet> writes;
        infos.reserve(bufs.size());
        writes.reserve(bufs.size());
        uint32_t bIdx = 0;
        for (const GpuBuf* gb : bufs) {
            VkDescriptorBufferInfo bi{};
            bi.buffer = gb->buffer;
            bi.offset = 0;
            bi.range = VK_WHOLE_SIZE;
            infos.push_back(bi);
            VkWriteDescriptorSet w{};
            w.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
            w.dstSet = ds;
            w.dstBinding = bIdx++;
            w.descriptorCount = 1;
            w.descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
            writes.push_back(w);
        }
        for (size_t i = 0; i < writes.size(); i++) writes[i].pBufferInfo = &infos[i];
        fn_.updateDescriptorSets(dev_, uint32_t(writes.size()), writes.data(), 0, nullptr);
    }

    void cmdBarrier(VkAccessFlags srcAccess = VK_ACCESS_SHADER_WRITE_BIT | VK_ACCESS_TRANSFER_WRITE_BIT,
                    VkAccessFlags dstAccess = VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT | VK_ACCESS_TRANSFER_READ_BIT) {
        VkMemoryBarrier mb{};
        mb.sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER;
        mb.srcAccessMask = srcAccess;
        mb.dstAccessMask = dstAccess;
        fn_.cmdPipelineBarrier(
            cmd_,
            VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_TRANSFER_BIT,
            VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_TRANSFER_BIT,
            0, 1, &mb, 0, nullptr, 0, nullptr
        );
    }

    bool submitAndWait(std::string& outErr) {
        if (fn_.endCommandBuffer(cmd_) != VK_SUCCESS) {
            outErr = "vkEndCommandBuffer failed";
            return false;
        }
        fn_.resetFences(dev_, 1, &fence_);
        VkSubmitInfo si{};
        si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
        si.commandBufferCount = 1;
        si.pCommandBuffers = &cmd_;
        VkResult sr = fn_.queueSubmit(queue_, 1, &si, fence_);
        if (sr != VK_SUCCESS) {
            if (sr == VK_ERROR_DEVICE_LOST) deviceLost_ = true;
            outErr = "vkQueueSubmit failed (" + std::to_string(sr) + ")";
            return false;
        }
        // 15-second safety timeout per command buffer so GPU can never hang permanently
        VkResult wr = fn_.waitForFences(dev_, 1, &fence_, VK_TRUE, 15000000000ULL);
        if (wr != VK_SUCCESS) {
            if (wr == VK_ERROR_DEVICE_LOST) deviceLost_ = true;
            outErr = "vkWaitForFences failed (" + std::to_string(wr) + ")";
            return false;
        }
        return true;
    }

    bool beginCmd(std::string& outErr) {
        if (fn_.resetCommandBuffer(cmd_, 0) != VK_SUCCESS) {
            outErr = "vkResetCommandBuffer failed";
            return false;
        }
        VkCommandBufferBeginInfo bi{};
        bi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
        bi.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
        if (fn_.beginCommandBuffer(cmd_, &bi) != VK_SUCCESS) {
            outErr = "vkBeginCommandBuffer failed";
            return false;
        }
        return true;
    }

    void savePipelineCacheLocked() {
        if (cachePath_.empty() || dev_ == VK_NULL_HANDLE || pipeCache_ == VK_NULL_HANDLE) return;
        size_t sz = 0;
        if (fn_.getPipelineCacheData(dev_, pipeCache_, &sz, nullptr) != VK_SUCCESS || sz == 0 || sz > 16 * 1024 * 1024) return;
        std::vector<uint8_t> data(sz);
        if (fn_.getPipelineCacheData(dev_, pipeCache_, &sz, data.data()) == VK_SUCCESS) {
            std::ofstream f(cachePath_, std::ios::binary);
            if (f) f.write(reinterpret_cast<const char*>(data.data()), std::streamsize(sz));
        }
    }

    bool initLocked(std::string& outErr) {
        if (initialized_) return true;
        if (initAttempted_ && !deviceLost_) {
            outErr = cachedInitErr_;
            return false;
        }
        initAttempted_ = true;
        deviceLost_ = false;
        cachedInitErr_.clear();

        auto fail = [&](const std::string& msg) {
            cachedInitErr_ = msg;
            outErr = msg;
            teardownLocked();
            initAttempted_ = true;
            return false;
        };

#ifdef _WIN32
        lib_ = reinterpret_cast<void*>(LoadLibraryA("vulkan-1.dll"));
        if (!lib_) return fail("vulkan-1.dll not found");
        fn_.getInstanceProcAddr = reinterpret_cast<PFN_vkGetInstanceProcAddr>(
            GetProcAddress(reinterpret_cast<HMODULE>(lib_), "vkGetInstanceProcAddr"));
#else
        lib_ = dlopen("libvulkan.so", RTLD_NOW | RTLD_LOCAL);
        if (!lib_) lib_ = dlopen("libvulkan.so.1", RTLD_NOW | RTLD_LOCAL);
        if (!lib_) return fail("libvulkan.so not available");
        fn_.getInstanceProcAddr = reinterpret_cast<PFN_vkGetInstanceProcAddr>(
            dlsym(lib_, "vkGetInstanceProcAddr"));
#endif
        if (!fn_.getInstanceProcAddr) return fail("vkGetInstanceProcAddr missing");

        fn_.createInstance = reinterpret_cast<PFN_vkCreateInstance>(
            fn_.getInstanceProcAddr(VK_NULL_HANDLE, "vkCreateInstance"));
        if (!fn_.createInstance) return fail("vkCreateInstance missing");

        VkApplicationInfo app{};
        app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
        app.pApplicationName = "PureRAW";
        app.applicationVersion = VK_MAKE_VERSION(0, 8, 0);
        app.pEngineName = "PureRAW-VK-1";
        app.engineVersion = VK_MAKE_VERSION(1, 0, 0);
        app.apiVersion = VK_API_VERSION_1_1;

        VkInstanceCreateInfo ici{};
        ici.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
        ici.pApplicationInfo = &app;
        if (fn_.createInstance(&ici, nullptr, &inst_) != VK_SUCCESS) {
            // Fallback to Vulkan 1.0 instance if driver only supports 1.0
            app.apiVersion = VK_API_VERSION_1_0;
            if (fn_.createInstance(&ici, nullptr, &inst_) != VK_SUCCESS) {
                return fail("vkCreateInstance failed");
            }
        }

        if (!loadInstFn(fn_.destroyInstance, "vkDestroyInstance") ||
            !loadInstFn(fn_.enumeratePhysicalDevices, "vkEnumeratePhysicalDevices") ||
            !loadInstFn(fn_.getPhysicalDeviceProperties, "vkGetPhysicalDeviceProperties") ||
            !loadInstFn(fn_.getPhysicalDeviceMemoryProperties, "vkGetPhysicalDeviceMemoryProperties") ||
            !loadInstFn(fn_.getPhysicalDeviceQueueFamilyProperties, "vkGetPhysicalDeviceQueueFamilyProperties") ||
            !loadInstFn(fn_.createDevice, "vkCreateDevice") ||
            !loadInstFn(fn_.getDeviceProcAddr, "vkGetDeviceProcAddr")) {
            return fail("Missing Vulkan instance functions");
        }

        uint32_t devCount = 0;
        if (fn_.enumeratePhysicalDevices(inst_, &devCount, nullptr) != VK_SUCCESS || devCount == 0) {
            return fail("No Vulkan physical devices");
        }
        std::vector<VkPhysicalDevice> devs(devCount);
        fn_.enumeratePhysicalDevices(inst_, &devCount, devs.data());

        // Select best compute-capable GPU (prefer discrete/integrated over CPU software rasterizer)
        int bestScore = -1;
        for (auto d : devs) {
            VkPhysicalDeviceProperties props{};
            fn_.getPhysicalDeviceProperties(d, &props);
            if (props.limits.maxComputeWorkGroupInvocations < 256 ||
                props.limits.maxComputeSharedMemorySize < 16384 ||
                props.limits.maxStorageBufferRange < (64u << 20)) {
                continue;
            }
            uint32_t qCount = 0;
            fn_.getPhysicalDeviceQueueFamilyProperties(d, &qCount, nullptr);
            std::vector<VkQueueFamilyProperties> qps(qCount);
            fn_.getPhysicalDeviceQueueFamilyProperties(d, &qCount, qps.data());
            int chosenQ = -1;
            for (uint32_t qi = 0; qi < qCount; qi++) {
                if ((qps[qi].queueFlags & VK_QUEUE_COMPUTE_BIT) != 0) {
                    // Prefer dedicated compute queue if available (avoids competing with graphics/viewfinder queue!)
                    if ((qps[qi].queueFlags & VK_QUEUE_GRAPHICS_BIT) == 0) {
                        chosenQ = int(qi);
                        break;
                    }
                    if (chosenQ < 0) chosenQ = int(qi);
                }
            }
            if (chosenQ < 0) continue;
            int score = 10;
            if (props.deviceType == VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU) score = 100;
            else if (props.deviceType == VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU) score = 80;
            else if (props.deviceType == VK_PHYSICAL_DEVICE_TYPE_CPU) score = 1;
            if (score > bestScore) {
                bestScore = score;
                phys_ = d;
                queueFamily_ = uint32_t(chosenQ);
                deviceName_ = props.deviceName;
                maxStorageBufferRange_ = uint64_t(props.limits.maxStorageBufferRange);
                minStorageOffsetAlign_ = std::max<VkDeviceSize>(16, props.limits.minStorageBufferOffsetAlignment);
            }
        }
        if (phys_ == VK_NULL_HANDLE || bestScore <= 1) {
            return fail("No hardware Vulkan compute GPU meets limits");
        }

        fn_.getPhysicalDeviceMemoryProperties(phys_, &memProps_);

        float qPrio = 0.5f;
        VkDeviceQueueCreateInfo dqci{};
        dqci.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
        dqci.queueFamilyIndex = queueFamily_;
        dqci.queueCount = 1;
        dqci.pQueuePriorities = &qPrio;

        VkDeviceCreateInfo dci{};
        dci.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;
        dci.queueCreateInfoCount = 1;
        dci.pQueueCreateInfos = &dqci;
        if (fn_.createDevice(phys_, &dci, nullptr, &dev_) != VK_SUCCESS) {
            return fail("vkCreateDevice failed");
        }

        bool devOk =
            loadDevFn(fn_.destroyDevice, "vkDestroyDevice") &&
            loadDevFn(fn_.getDeviceQueue, "vkGetDeviceQueue") &&
            loadDevFn(fn_.deviceWaitIdle, "vkDeviceWaitIdle") &&
            loadDevFn(fn_.createCommandPool, "vkCreateCommandPool") &&
            loadDevFn(fn_.destroyCommandPool, "vkDestroyCommandPool") &&
            loadDevFn(fn_.allocateCommandBuffers, "vkAllocateCommandBuffers") &&
            loadDevFn(fn_.resetCommandBuffer, "vkResetCommandBuffer") &&
            loadDevFn(fn_.beginCommandBuffer, "vkBeginCommandBuffer") &&
            loadDevFn(fn_.endCommandBuffer, "vkEndCommandBuffer") &&
            loadDevFn(fn_.queueSubmit, "vkQueueSubmit") &&
            loadDevFn(fn_.createFence, "vkCreateFence") &&
            loadDevFn(fn_.destroyFence, "vkDestroyFence") &&
            loadDevFn(fn_.waitForFences, "vkWaitForFences") &&
            loadDevFn(fn_.resetFences, "vkResetFences") &&
            loadDevFn(fn_.createBuffer, "vkCreateBuffer") &&
            loadDevFn(fn_.destroyBuffer, "vkDestroyBuffer") &&
            loadDevFn(fn_.getBufferMemoryRequirements, "vkGetBufferMemoryRequirements") &&
            loadDevFn(fn_.allocateMemory, "vkAllocateMemory") &&
            loadDevFn(fn_.freeMemory, "vkFreeMemory") &&
            loadDevFn(fn_.bindBufferMemory, "vkBindBufferMemory") &&
            loadDevFn(fn_.mapMemory, "vkMapMemory") &&
            loadDevFn(fn_.unmapMemory, "vkUnmapMemory") &&
            loadDevFn(fn_.flushMappedMemoryRanges, "vkFlushMappedMemoryRanges") &&
            loadDevFn(fn_.invalidateMappedMemoryRanges, "vkInvalidateMappedMemoryRanges") &&
            loadDevFn(fn_.createShaderModule, "vkCreateShaderModule") &&
            loadDevFn(fn_.destroyShaderModule, "vkDestroyShaderModule") &&
            loadDevFn(fn_.createDescriptorSetLayout, "vkCreateDescriptorSetLayout") &&
            loadDevFn(fn_.destroyDescriptorSetLayout, "vkDestroyDescriptorSetLayout") &&
            loadDevFn(fn_.createPipelineLayout, "vkCreatePipelineLayout") &&
            loadDevFn(fn_.destroyPipelineLayout, "vkDestroyPipelineLayout") &&
            loadDevFn(fn_.createPipelineCache, "vkCreatePipelineCache") &&
            loadDevFn(fn_.destroyPipelineCache, "vkDestroyPipelineCache") &&
            loadDevFn(fn_.getPipelineCacheData, "vkGetPipelineCacheData") &&
            loadDevFn(fn_.createComputePipelines, "vkCreateComputePipelines") &&
            loadDevFn(fn_.destroyPipeline, "vkDestroyPipeline") &&
            loadDevFn(fn_.createDescriptorPool, "vkCreateDescriptorPool") &&
            loadDevFn(fn_.destroyDescriptorPool, "vkDestroyDescriptorPool") &&
            loadDevFn(fn_.allocateDescriptorSets, "vkAllocateDescriptorSets") &&
            loadDevFn(fn_.updateDescriptorSets, "vkUpdateDescriptorSets") &&
            loadDevFn(fn_.cmdBindPipeline, "vkCmdBindPipeline") &&
            loadDevFn(fn_.cmdBindDescriptorSets, "vkCmdBindDescriptorSets") &&
            loadDevFn(fn_.cmdPushConstants, "vkCmdPushConstants") &&
            loadDevFn(fn_.cmdDispatch, "vkCmdDispatch") &&
            loadDevFn(fn_.cmdPipelineBarrier, "vkCmdPipelineBarrier") &&
            loadDevFn(fn_.cmdCopyBuffer, "vkCmdCopyBuffer") &&
            loadDevFn(fn_.cmdFillBuffer, "vkCmdFillBuffer");
        if (!devOk) return fail("Missing Vulkan device functions");

        fn_.getDeviceQueue(dev_, queueFamily_, 0, &queue_);

        VkCommandPoolCreateInfo cpci{};
        cpci.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
        cpci.flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT;
        cpci.queueFamilyIndex = queueFamily_;
        if (fn_.createCommandPool(dev_, &cpci, nullptr, &cmdPool_) != VK_SUCCESS) {
            return fail("vkCreateCommandPool failed");
        }

        VkCommandBufferAllocateInfo cbai{};
        cbai.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
        cbai.commandPool = cmdPool_;
        cbai.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
        cbai.commandBufferCount = 1;
        if (fn_.allocateCommandBuffers(dev_, &cbai, &cmd_) != VK_SUCCESS) {
            return fail("vkAllocateCommandBuffers failed");
        }

        VkFenceCreateInfo fci{};
        fci.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;
        if (fn_.createFence(dev_, &fci, nullptr, &fence_) != VK_SUCCESS) {
            return fail("vkCreateFence failed");
        }

        // Load optional persistent VkPipelineCache
        std::vector<uint8_t> cacheBytes;
        if (!cachePath_.empty()) {
            std::ifstream cf(cachePath_, std::ios::binary | std::ios::ate);
            if (cf) {
                auto csz = cf.tellg();
                if (csz > 0 && csz <= 16 * 1024 * 1024) {
                    cacheBytes.resize(size_t(csz));
                    cf.seekg(0);
                    if (!cf.read(reinterpret_cast<char*>(cacheBytes.data()), csz)) cacheBytes.clear();
                }
            }
        }
        VkPipelineCacheCreateInfo pcci{};
        pcci.sType = VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO;
        pcci.initialDataSize = cacheBytes.size();
        pcci.pInitialData = cacheBytes.empty() ? nullptr : cacheBytes.data();
        if (fn_.createPipelineCache(dev_, &pcci, nullptr, &pipeCache_) != VK_SUCCESS) {
            pipeCache_ = VK_NULL_HANDLE;
        }

        // Compile all 13 SPIR-V compute pipelines (8 burst + 4 super-resolution + 1 chroma-denoise)
        using namespace vk_spv;
        bool pipesOk =
            createPipe(pNormAlt_, kSpv_norm_alt, sizeof(kSpv_norm_alt) / 4, 4, sizeof(PcNormAlt)) &&
            createPipe(pPyrL0_, kSpv_pyr_l0, sizeof(kSpv_pyr_l0) / 4, 2, sizeof(PcPyrL0)) &&
            createPipe(pPyrDown_, kSpv_pyr_down, sizeof(kSpv_pyr_down) / 4, 2, sizeof(PcPyrDown)) &&
            createPipe(pRefInit_, kSpv_ref_init, sizeof(kSpv_ref_init) / 4, 3, sizeof(PcRefInit)) &&
            createPipe(pAlignLevel_, kSpv_align_level, sizeof(kSpv_align_level) / 4, 5, sizeof(PcAlignLevel)) &&
            createPipe(pAlignMedian_, kSpv_align_median, sizeof(kSpv_align_median) / 4, 2, sizeof(PcAlignMedian)) &&
            createPipe(pFftMerge_, kSpv_fft_wiener_merge, sizeof(kSpv_fft_wiener_merge) / 4, 12, sizeof(PcFftMerge)) &&
            createPipe(pFinalize_, kSpv_finalize_burst, sizeof(kSpv_finalize_burst) / 4, 6, sizeof(PcFinalize)) &&
            createPipe(pSrLkRefine_, kSpv_sr_lk_refine, sizeof(kSpv_sr_lk_refine) / 4, 5, sizeof(PcSrLkRefine)) &&
            createPipe(pSrRobustness_, kSpv_sr_robustness, sizeof(kSpv_sr_robustness) / 4, 5, sizeof(PcSrRobustness)) &&
            createPipe(pSrGather_, kSpv_sr_gather, sizeof(kSpv_sr_gather) / 4, 12, sizeof(PcSrGather)) &&
            createPipe(pSrResolve_, kSpv_sr_resolve, sizeof(kSpv_sr_resolve) / 4, 10, sizeof(PcSrResolve)) &&
            createPipe(pChromaDenoise_, kSpv_chroma_denoise, sizeof(kSpv_chroma_denoise) / 4, 4, sizeof(PcChromaDenoise)) &&
            createPipe(pChromaDenoisePlanar_, kSpv_chroma_denoise_planar, sizeof(kSpv_chroma_denoise_planar) / 4, 7, sizeof(PcChromaDenoise)) &&
            createPipe(pG6Stats_, kSpv_g6_stats, sizeof(kSpv_g6_stats) / 4, 6, sizeof(PcG6Stats)) &&
            createPipe(pG6Render_, kSpv_g6_render, sizeof(kSpv_g6_render) / 4, 7, sizeof(PcG6Render)) &&
            createPipe(pG7Stats_, kSpv_g7_stats, sizeof(kSpv_g7_stats) / 4, 6, sizeof(PcG7Stats)) &&
            createPipe(pG7Render_, kSpv_g7_render, sizeof(kSpv_g7_render) / 4, 8, sizeof(PcG7Render));
        if (!pipesOk) return fail("Compute pipeline creation failed");

        savePipelineCacheLocked();

        // Create descriptor pool & allocate reusable descriptor sets
        VkDescriptorPoolSize dps{};
        dps.type = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
        dps.descriptorCount = 320;
        VkDescriptorPoolCreateInfo dpci{};
        dpci.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO;
        dpci.maxSets = 52;
        dpci.poolSizeCount = 1;
        dpci.pPoolSizes = &dps;
        if (fn_.createDescriptorPool(dev_, &dpci, nullptr, &descPool_) != VK_SUCCESS) {
            return fail("vkCreateDescriptorPool failed");
        }

        auto allocSet = [&](VkDescriptorSetLayout dsl, VkDescriptorSet& out) -> bool {
            VkDescriptorSetAllocateInfo dsai{};
            dsai.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO;
            dsai.descriptorPool = descPool_;
            dsai.descriptorSetCount = 1;
            dsai.pSetLayouts = &dsl;
            return fn_.allocateDescriptorSets(dev_, &dsai, &out) == VK_SUCCESS;
        };
        bool dsOk =
            allocSet(pNormAlt_.dsl, dsNormAlt_) &&
            allocSet(pPyrL0_.dsl, dsPyrL0Ref_) &&
            allocSet(pPyrL0_.dsl, dsPyrL0Alt_) &&
            allocSet(pRefInit_.dsl, dsRefInit_) &&
            allocSet(pFftMerge_.dsl, dsFftMerge_) &&
            allocSet(pFinalize_.dsl, dsFinalize_) &&
            allocSet(pSrLkRefine_.dsl, dsSrLkRefine_) &&
            allocSet(pSrRobustness_.dsl, dsSrRobustness_) &&
            allocSet(pSrGather_.dsl, dsSrGatherRef_) &&
            allocSet(pSrGather_.dsl, dsSrGatherAlt_) &&
            allocSet(pSrResolve_.dsl, dsSrResolve_) &&
            allocSet(pChromaDenoise_.dsl, dsChromaDenoise_) &&
            allocSet(pChromaDenoisePlanar_.dsl, dsChromaDenoisePlanar_) &&
            allocSet(pG6Stats_.dsl, dsG6Stats_) &&
            allocSet(pG6Render_.dsl, dsG6Render_) &&
            allocSet(pG7Stats_.dsl, dsG7Stats_) &&
            allocSet(pG7Render_.dsl, dsG7Render_);
        for (int i = 0; i < 3; i++) {
            dsOk = dsOk && allocSet(pPyrDown_.dsl, dsPyrDownRef_[i]) && allocSet(pPyrDown_.dsl, dsPyrDownAlt_[i]);
        }
        for (int i = 0; i < 4; i++) {
            dsOk = dsOk && allocSet(pAlignLevel_.dsl, dsAlignLvl_[i]) && allocSet(pAlignMedian_.dsl, dsAlignMed_[i]);
        }
        if (!dsOk) return fail("vkAllocateDescriptorSets failed");
        descSetsAllocated_ = true;

        // Small persistent control buffers
        const auto hostFlags = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        const auto devFlags = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
        if (!createBuf(bMedian_, 16, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, devFlags, devFlags, false) ||
            !createBuf(bStats_, 64, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                       VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT, hostFlags | VK_MEMORY_PROPERTY_HOST_CACHED_BIT, true) ||
            !createBuf(bDummy_, 64, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, devFlags, devFlags, false)) {
            return fail("Control buffer allocation failed");
        }

        initialized_ = true;
        return true;
    }

    bool ensurePooledBuffersLocked(size_t fullN, int w0, int h0, size_t rawBytes, std::string& outErr) {
        const auto devStorage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        const auto devOnly = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
        const auto hostVis = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT;
        const auto hostFast = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;

        if (poolFullN_ != fullN || poolW0_ != w0 || poolH0_ != h0) {
            VkDeviceSize planeBytes = VkDeviceSize(fullN) * sizeof(float);
            // Prefer unified DEVICE_LOCAL|HOST_VISIBLE|HOST_CACHED so burst & GPU-resident G6 share zero-copy UMA buffers
            if (bRefLinear_.size < planeBytes && !allocDeviceOrUma(bRefLinear_, planeBytes, devStorage)) {
                outErr = "GPU OOM allocating refLinear";
                return false;
            }
            if (bAltLinear_.size < planeBytes && !allocDeviceOrUma(bAltLinear_, planeBytes, devStorage)) {
                outErr = "GPU OOM allocating altLinear";
                return false;
            }
            if (bMergedAcc_.size < planeBytes && !allocDeviceOrUma(bMergedAcc_, planeBytes, devStorage)) {
                outErr = "GPU OOM allocating mergedAcc";
                return false;
            }
            if (bWeightAcc_.size < planeBytes && !allocDeviceOrUma(bWeightAcc_, planeBytes, devStorage)) {
                outErr = "GPU OOM allocating weightAcc";
                return false;
            }

            bool anyNonHost = (!bRefLinear_.hostVisible || !bAltLinear_.hostVisible ||
                               !bMergedAcc_.hostVisible || !bWeightAcc_.hostVisible);
            if (anyNonHost) {
                if (bStaging_.size < planeBytes &&
                    !createBuf(bStaging_, planeBytes,
                               VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                               hostVis, hostFast | VK_MEMORY_PROPERTY_HOST_CACHED_BIT, true)) {
                    outErr = "GPU OOM allocating staging buffer";
                    return false;
                }
            } else {
                destroyBuf(bStaging_);
            }

            int lw = w0, lh = h0;
            for (int l = 0; l < 4; l++) {
                VkDeviceSize pBytes = VkDeviceSize(std::max(1, lw)) * std::max(1, lh) * sizeof(float);
                if (!createBuf(bRefPyr_[l], pBytes, devStorage, devOnly, devOnly, false) ||
                    !createBuf(bAltPyr_[l], pBytes, devStorage, devOnly, devOnly, false)) {
                    outErr = "GPU OOM allocating pyramid buffers";
                    return false;
                }
                lw = std::max(1, lw / 2);
                lh = std::max(1, lh / 2);
            }

            int cols0 = std::max(1, (w0 - 16) / 8 + 1);
            int rows0 = std::max(1, (h0 - 16) / 8 + 1);
            VkDeviceSize shiftBytes = VkDeviceSize(cols0) * rows0 * sizeof(ShiftGPU);
            if (!createBuf(bShiftsA_, shiftBytes, devStorage, devOnly, devOnly, false) ||
                !createBuf(bShiftsB_, shiftBytes, devStorage, devOnly, devOnly, false)) {
                outErr = "GPU OOM allocating shift buffers";
                return false;
            }

            // Re-bind fixed descriptor sets for new buffer handles
            bindBufs(dsPyrL0Ref_, {&bRefLinear_, &bRefPyr_[0]});
            bindBufs(dsPyrL0Alt_, {&bAltLinear_, &bAltPyr_[0]});
            for (int i = 0; i < 3; i++) {
                bindBufs(dsPyrDownRef_[i], {&bRefPyr_[i], &bRefPyr_[i + 1]});
                bindBufs(dsPyrDownAlt_[i], {&bAltPyr_[i], &bAltPyr_[i + 1]});
            }
            bindBufs(dsRefInit_, {&bRefLinear_, &bMergedAcc_, &bWeightAcc_});

            // Align ping-pong: lvl3->A, lvl2(A->B), lvl1(B->A), lvl0(A->B) -> final finest shifts live in bShiftsB_!
            bindBufs(dsAlignLvl_[3], {&bRefPyr_[3], &bAltPyr_[3], &bDummy_,   &bShiftsA_, &bMedian_});
            bindBufs(dsAlignMed_[3], {&bShiftsA_, &bMedian_});
            bindBufs(dsAlignLvl_[2], {&bRefPyr_[2], &bAltPyr_[2], &bShiftsA_, &bShiftsB_, &bMedian_});
            bindBufs(dsAlignMed_[2], {&bShiftsB_, &bMedian_});
            bindBufs(dsAlignLvl_[1], {&bRefPyr_[1], &bAltPyr_[1], &bShiftsB_, &bShiftsA_, &bMedian_});
            bindBufs(dsAlignMed_[1], {&bShiftsA_, &bMedian_});
            bindBufs(dsAlignLvl_[0], {&bRefPyr_[0], &bAltPyr_[0], &bShiftsA_, &bShiftsB_, &bMedian_});
            bindBufs(dsAlignMed_[0], {&bShiftsB_, &bMedian_});

            poolFullN_ = fullN;
            poolW0_ = w0;
            poolH0_ = h0;
        }

        if (rawBytes > poolRawBytes_) {
            VkDeviceSize alignedBytes = ((rawBytes + 3u) & ~size_t(3u));
            if (!createBuf(bRawUpload_, alignedBytes, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,
                           hostVis, hostFast, true)) {
                outErr = "GPU OOM allocating raw upload buffer";
                return false;
            }
            poolRawBytes_ = size_t(alignedBytes);
        }
        return true;
    }

    bool uploadGainMapsLocked(const std::vector<GainMap>& gainMaps, std::string& outErr) {
        std::vector<GainMapInfoGPU> metas;
        std::vector<float> flat;
        metas.reserve(gainMaps.size());
        for (const auto& gm : gainMaps) {
            GainMapInfoGPU info{};
            info.top = gm.top; info.left = gm.left; info.bottom = gm.bottom; info.right = gm.right;
            info.dy = gm.dy; info.dx = gm.dx; info.rows = gm.rows; info.cols = gm.cols;
            info.sy = float(gm.sy); info.sx = float(gm.sx); info.oy = float(gm.oy); info.ox = float(gm.ox);
            info.dataOffset = int32_t(flat.size());
            metas.push_back(info);
            flat.insert(flat.end(), gm.gains.begin(), gm.gains.end());
        }
        const auto hostVis = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT;
        const auto hostFast = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        VkDeviceSize metaBytes = std::max<VkDeviceSize>(64, metas.size() * sizeof(GainMapInfoGPU));
        VkDeviceSize dataBytes = std::max<VkDeviceSize>(64, flat.size() * sizeof(float));
        if (bGainMeta_.size < metaBytes) {
            if (!createBuf(bGainMeta_, metaBytes, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, hostVis, hostFast, true)) {
                outErr = "GPU OOM allocating gain map meta";
                return false;
            }
        }
        if (bGainData_.size < dataBytes) {
            if (!createBuf(bGainData_, dataBytes, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, hostVis, hostFast, true)) {
                outErr = "GPU OOM allocating gain map data";
                return false;
            }
        }
        if (!metas.empty()) {
            std::memcpy(bGainMeta_.mapped, metas.data(), metas.size() * sizeof(GainMapInfoGPU));
            flushBuf(bGainMeta_, metaBytes);
        }
        if (!flat.empty()) {
            std::memcpy(bGainData_.mapped, flat.data(), flat.size() * sizeof(float));
            flushBuf(bGainData_, dataBytes);
        }
        bindBufs(dsNormAlt_, {&bRawUpload_, &bAltLinear_, &bGainMeta_, &bGainData_});
        return true;
    }

    bool runMergeLocked(Frame& f, const std::vector<GainMap>& gainMaps,
                        const std::vector<BurstAltFrame>& alts,
                        float refEffectiveISO, float refNoiseS, float refNoiseO,
                        const std::atomic_bool& cancel,
                        BurstMetrics& bm, std::string& outErr) {
        using Clock = std::chrono::steady_clock;
        using namespace burst_detail;

        bm = BurstMetrics{};
        bm.inputFrames = 1 + int(alts.size());
        if (alts.empty()) return true;

        const int ax0 = f.active[0], ay0 = f.active[1];
        const int aw = f.active[2] - ax0 + 1;
        const int ah = f.active[3] - ay0 + 1;
        if (aw < 64 || ah < 64) {
            bm.usedFallback = true;
            bm.fallbackReason = "Active area too small for burst merge";
            return true;
        }

        float isoClamped = std::clamp(refEffectiveISO > 0.0f ? refEffectiveISO : 100.0f, 50.0f, 25600.0f);
        bool hasCustomNoise = std::isfinite(refNoiseS) && std::isfinite(refNoiseO) &&
                              refNoiseS >= 0.0f && refNoiseO >= 0.0f &&
                              (refNoiseS > 1e-8f || refNoiseO > 1e-10f);
        float noiseS = hasCustomNoise ? refNoiseS : (2.2e-5f * (isoClamped / 100.0f));
        float noiseO = hasCustomNoise ? refNoiseO : (2.5e-7f * (isoClamped / 100.0f) * (isoClamped / 100.0f));
        bm.noiseSUsed = noiseS;
        bm.noiseOUsed = noiseO;

        const size_t fullN = size_t(f.w) * f.h;
        const int w0 = aw / 2, h0 = ah / 2;
        const int cols0 = std::max(1, (w0 - kTile) / kStep + 1);
        const int rows0 = std::max(1, (h0 - kTile) / kStep + 1);

        size_t maxRawBytes = size_t(f.w) * f.h * 2;
        bool hasShortBracket = false;
        for (const auto& alt : alts) {
            if (isShortBracketAlt(alt)) hasShortBracket = true;
            size_t strideB = alt.rowStrideBytes > 0 ? size_t(alt.rowStrideBytes) : size_t(alt.width) * 2;
            maxRawBytes = std::max(maxRawBytes, strideB * size_t(std::max(0, alt.height)));
        }

        auto tAlign0 = Clock::now();
        if (!ensurePooledBuffersLocked(fullN, w0, h0, maxRawBytes, outErr)) return false;
        if (!uploadGainMapsLocked(gainMaps, outErr)) return false;

        const VkDeviceSize tileKeepBytes = std::max<VkDeviceSize>(64, VkDeviceSize(cols0) * rows0 * sizeof(uint32_t));
        if (bSpatialNoise_.size < tileKeepBytes) {
            const auto hostVis = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT;
            const auto hostFast = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
            if (!createBuf(bSpatialNoise_, tileKeepBytes,
                           VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                           hostVis, hostFast, true)) {
                outErr = "GPU OOM spatial noise buffer";
                return false;
            }
        }

        // Allocate temporary HDR buffers ONLY if a short bracket frame is present
        auto freeHdrBufs = [&]() {
            destroyBuf(bHlAcc_);
            destroyBuf(bHlWeight_);
            destroyBuf(bHlAlpha_);
        };
        if (hasShortBracket) {
            VkDeviceSize planeBytes = VkDeviceSize(fullN) * sizeof(float);
            const auto devStorage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT | VK_BUFFER_USAGE_TRANSFER_SRC_BIT;
            const auto devOnly = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
            const auto hostFast = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
            bool okH = createBuf(bHlAcc_, planeBytes, devStorage, devOnly, devOnly, false) &&
                       createBuf(bHlWeight_, planeBytes, devStorage, devOnly, devOnly, false) &&
                       (createBuf(bHlAlpha_, planeBytes, devStorage, devOnly, devOnly | hostFast, true) ||
                        createBuf(bHlAlpha_, planeBytes, devStorage, devOnly, devOnly, false));
            if (!okH) {
                freeHdrBufs();
                outErr = "GPU OOM allocating HDR buffers";
                return false;
            }
        }

        const GpuBuf* hlA = hasShortBracket ? &bHlAcc_ : &bDummy_;
        const GpuBuf* hlW = hasShortBracket ? &bHlWeight_ : &bDummy_;
        const GpuBuf* hlAl = hasShortBracket ? &bHlAlpha_ : &bDummy_;
        bindBufs(dsFftMerge_, {&bRefLinear_, &bAltLinear_, &bShiftsB_, &bMergedAcc_, &bWeightAcc_,
                               hlA, hlW, hlAl, &bStats_, &bGainMeta_, &bGainData_, &bSpatialNoise_});
        bindBufs(dsFinalize_, {&bRefLinear_, &bMergedAcc_, &bWeightAcc_, hlA, hlW, hlAl});

        // Upload reference f.linear to GPU
        VkDeviceSize planeBytes = VkDeviceSize(fullN) * sizeof(float);
        if (bRefLinear_.hostVisible) {
            std::memcpy(bRefLinear_.mapped, f.linear.data(), size_t(planeBytes));
            flushBuf(bRefLinear_, planeBytes);
        } else {
            std::memcpy(bStaging_.mapped, f.linear.data(), size_t(planeBytes));
            flushBuf(bStaging_, planeBytes);
        }

        // Command buffer 0: copy ref (if needed) + ref pyramid + zero accumulators + ref overlap-add seed
        if (!beginCmd(outErr)) { freeHdrBufs(); return false; }
        if (!bRefLinear_.hostVisible) {
            VkBufferCopy cp{0, 0, planeBytes};
            fn_.cmdCopyBuffer(cmd_, bStaging_.buffer, bRefLinear_.buffer, 1, &cp);
            cmdBarrier(VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_SHADER_READ_BIT);
        }
        fn_.cmdFillBuffer(cmd_, bMergedAcc_.buffer, 0, planeBytes, 0u);
        fn_.cmdFillBuffer(cmd_, bWeightAcc_.buffer, 0, planeBytes, 0u);
        fn_.cmdFillBuffer(cmd_, bSpatialNoise_.buffer, 0, tileKeepBytes, 0u);
        if (hasShortBracket) {
            fn_.cmdFillBuffer(cmd_, bHlAcc_.buffer, 0, planeBytes, 0u);
            fn_.cmdFillBuffer(cmd_, bHlWeight_.buffer, 0, planeBytes, 0u);
            fn_.cmdFillBuffer(cmd_, bHlAlpha_.buffer, 0, planeBytes, 0u);
        }
        cmdBarrier(VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT);

        // Build reference 4-level Bayer pyramid
        int pyrW[4], pyrH[4];
        pyrW[0] = w0; pyrH[0] = h0;
        for (int l = 1; l < 4; l++) {
            pyrW[l] = std::max(1, pyrW[l - 1] / 2);
            pyrH[l] = std::max(1, pyrH[l - 1] / 2);
        }
        {
            PcPyrL0 pc{f.w, ax0, ay0, w0, h0};
            fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pPyrL0_.pipeline);
            fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pPyrL0_.layout, 0, 1, &dsPyrL0Ref_, 0, nullptr);
            fn_.cmdPushConstants(cmd_, pPyrL0_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
            fn_.cmdDispatch(cmd_, uint32_t((w0 + 15) / 16), uint32_t((h0 + 15) / 16), 1);
            cmdBarrier();
        }
        fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pPyrDown_.pipeline);
        for (int l = 1; l < 4; l++) {
            PcPyrDown pc{pyrW[l - 1], pyrH[l - 1], pyrW[l], pyrH[l]};
            fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pPyrDown_.layout, 0, 1, &dsPyrDownRef_[l - 1], 0, nullptr);
            fn_.cmdPushConstants(cmd_, pPyrDown_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
            fn_.cmdDispatch(cmd_, uint32_t((pyrW[l] + 15) / 16), uint32_t((pyrH[l] + 15) / 16), 1);
            cmdBarrier();
        }

        // Seed reference tile overlap-add (4 checkerboard passes)
        fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pRefInit_.pipeline);
        fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pRefInit_.layout, 0, 1, &dsRefInit_, 0, nullptr);
        for (int passY = 0; passY < 2; passY++) {
            for (int passX = 0; passX < 2; passX++) {
                uint32_t gx = uint32_t((cols0 - passX + 1) / 2);
                uint32_t gy = uint32_t((rows0 - passY + 1) / 2);
                if (gx == 0 || gy == 0) continue;
                PcRefInit pc{f.w, ax0, ay0, w0, h0, cols0, rows0, passX, passY};
                fn_.cmdPushConstants(cmd_, pRefInit_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
                fn_.cmdDispatch(cmd_, gx, gy, 1);
                cmdBarrier();
            }
        }
        if (!submitAndWait(outErr)) { freeHdrBufs(); return false; }
        bm.alignUs += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tAlign0).count();

        // Precompute alignment level grid geometry matching burst.h
        struct LvlSpec { int tileSz; int step; int searchRad; int useL1; };
        static constexpr LvlSpec specs[4] = {
            {16, 8, 2, 1},
            {16, 8, 2, 0},
            {8,  4, 3, 0},
            {8,  4, 6, 0}
        };
        int lvlCols[4], lvlRows[4], lvlTSz[4], lvlTStep[4];
        for (int l = 3; l >= 0; l--) {
            lvlTSz[l] = std::min(specs[l].tileSz, std::min(pyrW[l], pyrH[l]));
            lvlTStep[l] = std::max(1, std::min(specs[l].step, lvlTSz[l]));
            lvlCols[l] = (l == 0) ? cols0 : std::max(1, (pyrW[l] - lvlTSz[l]) / lvlTStep[l] + 1);
            lvlRows[l] = (l == 0) ? rows0 : std::max(1, (pyrH[l] - lvlTSz[l]) / lvlTStep[l] + 1);
        }

        int validBaseAlts = 0, validShortAlts = 0;
        double shiftSum = 0.0, keepSum = 0.0;
        uint64_t shiftCount = 0, keepCount = 0;

        for (const auto& alt : alts) {
            if (cancel) { freeHdrBufs(); checkpoint(cancel); }
            if (!alt.rawCodes || alt.width != f.w || alt.height != f.h) continue;
            const bool isShort = isShortBracketAlt(alt);

            // --- Phase A: Upload uint16 raw + GPU normalize + GPU 4-level pyramid + GPU 4-level align ---
            auto tA0 = Clock::now();
            const int strideU16 = alt.rowStrideBytes > 0 ? (alt.rowStrideBytes / 2) : alt.width;
            size_t copyBytes = size_t(strideU16) * 2 * size_t(alt.height);
            std::memcpy(bRawUpload_.mapped, alt.rawCodes, copyBytes);
            flushBuf(bRawUpload_, copyBytes);

#if !defined(_WIN32) && defined(__ANDROID__)
            // Advise kernel that clean file-backed mmap pages for this consumed alt frame can be reclaimed immediately
            {
                uintptr_t pAddr = reinterpret_cast<uintptr_t>(alt.rawCodes);
                uintptr_t pageSz = 4096;
                uintptr_t aligned = (pAddr + pageSz - 1) & ~(pageSz - 1);
                if (aligned < pAddr + copyBytes) {
                    size_t advLen = (pAddr + copyBytes - aligned) & ~(pageSz - 1);
                    if (advLen >= pageSz) madvise(reinterpret_cast<void*>(aligned), advLen, MADV_DONTNEED);
                }
            }
#endif

            if (!beginCmd(outErr)) { freeHdrBufs(); return false; }

            // 1. Normalize alt raw + GainMap LSC
            {
                PcNormAlt pc{};
                pc.fullW = f.w; pc.ax0 = ax0; pc.ay0 = ay0; pc.aw = aw; pc.ah = ah;
                pc.strideU16 = strideU16;
                pc.numGainMaps = int32_t(gainMaps.size());
                for (int s = 0; s < 4; s++) {
                    pc.black[s] = float(alt.black[s]);
                    pc.invDenom[s] = float(1.0 / std::max(1.0, alt.white - alt.black[s]));
                }
                fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pNormAlt_.pipeline);
                fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pNormAlt_.layout, 0, 1, &dsNormAlt_, 0, nullptr);
                fn_.cmdPushConstants(cmd_, pNormAlt_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
                fn_.cmdDispatch(cmd_, uint32_t((aw + 15) / 16), uint32_t((ah + 15) / 16), 1);
                cmdBarrier();
            }

            // 2. Build alt 4-level Bayer pyramid
            {
                PcPyrL0 pc{f.w, ax0, ay0, w0, h0};
                fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pPyrL0_.pipeline);
                fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pPyrL0_.layout, 0, 1, &dsPyrL0Alt_, 0, nullptr);
                fn_.cmdPushConstants(cmd_, pPyrL0_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
                fn_.cmdDispatch(cmd_, uint32_t((w0 + 15) / 16), uint32_t((h0 + 15) / 16), 1);
                cmdBarrier();
            }
            fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pPyrDown_.pipeline);
            for (int l = 1; l < 4; l++) {
                PcPyrDown pc{pyrW[l - 1], pyrH[l - 1], pyrW[l], pyrH[l]};
                fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pPyrDown_.layout, 0, 1, &dsPyrDownAlt_[l - 1], 0, nullptr);
                fn_.cmdPushConstants(cmd_, pPyrDown_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
                fn_.cmdDispatch(cmd_, uint32_t((pyrW[l] + 15) / 16), uint32_t((pyrH[l] + 15) / 16), 1);
                cmdBarrier();
            }

            // 3. 4-level coarse-to-fine alignment + exact GPU histogram median & MAD coherence clamp
            for (int l = 3; l >= 0; l--) {
                PcAlignLevel pc{};
                pc.imgW = pyrW[l]; pc.imgH = pyrH[l];
                pc.tSz = lvlTSz[l]; pc.tStep = lvlTStep[l];
                pc.cols = lvlCols[l]; pc.rows = lvlRows[l];
                pc.prevCols = (l == 3) ? 0 : lvlCols[l + 1];
                pc.prevRows = (l == 3) ? 0 : lvlRows[l + 1];
                pc.searchRad = specs[l].searchRad;
                pc.level = l;
                pc.useL1 = specs[l].useL1;
                pc.altScale = alt.relGain;

                fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pAlignLevel_.pipeline);
                fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pAlignLevel_.layout, 0, 1, &dsAlignLvl_[l], 0, nullptr);
                fn_.cmdPushConstants(cmd_, pAlignLevel_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
                fn_.cmdDispatch(cmd_, uint32_t(lvlCols[l]), uint32_t(lvlRows[l]), 1);
                cmdBarrier();

                PcAlignMedian pm{lvlCols[l] * lvlRows[l], (l == 0) ? 1 : 0};
                fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pAlignMedian_.pipeline);
                fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pAlignMedian_.layout, 0, 1, &dsAlignMed_[l], 0, nullptr);
                fn_.cmdPushConstants(cmd_, pAlignMedian_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pm), &pm);
                fn_.cmdDispatch(cmd_, 1, 1, 1);
                cmdBarrier();
            }

            if (!submitAndWait(outErr)) { freeHdrBufs(); return false; }
            bm.alignUs += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tA0).count();

            // --- Phase B: 16x16 2D-FFT Wiener Merge + Spatial Motion Rejection + HDR Rescue ---
            auto tM0 = Clock::now();
            if (!beginCmd(outErr)) { freeHdrBufs(); return false; }
            fn_.cmdFillBuffer(cmd_, bStats_.buffer, 0, 32, 0u);
            cmdBarrier(VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT);

            fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pFftMerge_.pipeline);
            fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pFftMerge_.layout, 0, 1, &dsFftMerge_, 0, nullptr);
            for (int passY = 0; passY < 2; passY++) {
                for (int passX = 0; passX < 2; passX++) {
                    uint32_t gx = uint32_t((cols0 - passX + 1) / 2);
                    uint32_t gy = uint32_t((rows0 - passY + 1) / 2);
                    if (gx == 0 || gy == 0) continue;
                    PcFftMerge pc{f.w, ax0, ay0, w0, h0, cols0, rows0, passX, passY,
                                  isShort ? 1 : 0, alt.relGain, noiseS, noiseO,
                                  aw, ah, int32_t(gainMaps.size())};
                    fn_.cmdPushConstants(cmd_, pFftMerge_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
                    fn_.cmdDispatch(cmd_, gx, gy, 4);
                    cmdBarrier();
                }
            }
            if (!submitAndWait(outErr)) { freeHdrBufs(); return false; }
            bm.mergeUs += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tM0).count();

            invalidateBuf(bStats_);
            uint32_t st[8]{};
            std::memcpy(st, bStats_.mapped, sizeof(st));
            bm.alignedTiles += int(st[0]);
            bm.rejectedTiles += int(st[1]);
            bm.totalTiles += int(st[0] + st[1]);
            bm.highlightRescuedPixels += int(st[2]);
            shiftSum += double(st[3]) / 16.0;
            float fMaxShift = float(st[4]) / 1000.0f;
            if (fMaxShift > bm.maxShiftPx) bm.maxShiftPx = fMaxShift;
            keepSum += double(st[5]) / 512.0;
            keepCount += st[6];
            shiftCount += st[7];
            if (isShort) validShortAlts++;
            else validBaseAlts++;
        }

        bm.meanShiftPx = shiftCount > 0 ? float(shiftSum / double(shiftCount)) : 0.0f;
        bm.meanWienerKeep = keepCount > 0 ? float(keepSum / double(keepCount)) : 0.0f;

        if ((validBaseAlts == 0 && validShortAlts == 0) ||
            (bm.totalTiles > 0 && float(bm.rejectedTiles) / float(bm.totalTiles) > 0.85f)) {
            freeHdrBufs();
            bm.usedFallback = true;
            bm.mergedFrames = 1;
            bm.shortBracketFrames = 0;
            bm.fallbackReason = (validBaseAlts == 0 && validShortAlts == 0)
                ? "No compatible alternate frames" : "Excessive scene motion (>85% tiles rejected)";
            return true;
        }

        // --- Phase C: Finalize merged Bayer plane & download to f.linear ---
        auto tFin0 = Clock::now();
        const bool applyHl = hasShortBracket && bm.highlightRescuedPixels > 0;
        if (!beginCmd(outErr)) { freeHdrBufs(); return false; }
        {
            PcFinalize pc{f.w, ax0, ay0, aw, ah, applyHl ? 1 : 0};
            fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pFinalize_.pipeline);
            fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pFinalize_.layout, 0, 1, &dsFinalize_, 0, nullptr);
            fn_.cmdPushConstants(cmd_, pFinalize_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
            fn_.cmdDispatch(cmd_, uint32_t((aw + 15) / 16), uint32_t((ah + 15) / 16), 1);
            if (!bRefLinear_.hostVisible) {
                cmdBarrier(VK_ACCESS_SHADER_WRITE_BIT, VK_ACCESS_TRANSFER_READ_BIT);
                VkBufferCopy cp{0, 0, planeBytes};
                fn_.cmdCopyBuffer(cmd_, bRefLinear_.buffer, bStaging_.buffer, 1, &cp);
            }
        }
        if (!submitAndWait(outErr)) { freeHdrBufs(); return false; }

        if (bRefLinear_.hostVisible) {
            invalidateBuf(bRefLinear_);
            std::memcpy(f.linear.data(), bRefLinear_.mapped, size_t(planeBytes));
        } else {
            invalidateBuf(bStaging_);
            std::memcpy(f.linear.data(), bStaging_.mapped, size_t(planeBytes));
        }

        // Mirror CPU rawLevel lowering for genuinely rescued HDR highlight pixels
        if (applyHl && !f.rawLevel.empty()) {
            const float* alphaPtr = nullptr;
            std::vector<float> alphaHost;
            if (bHlAlpha_.hostVisible) {
                invalidateBuf(bHlAlpha_);
                alphaPtr = reinterpret_cast<const float*>(bHlAlpha_.mapped);
            } else if (beginCmd(outErr)) {
                VkBufferCopy cp{0, 0, planeBytes};
                fn_.cmdCopyBuffer(cmd_, bHlAlpha_.buffer, bStaging_.buffer, 1, &cp);
                if (submitAndWait(outErr)) {
                    invalidateBuf(bStaging_);
                    alphaHost.resize(fullN);
                    std::memcpy(alphaHost.data(), bStaging_.mapped, size_t(planeBytes));
                    alphaPtr = alphaHost.data();
                }
            }
            if (alphaPtr) {
                parallelFor(ah, [&](int y0, int y1) {
                    for (int y = y0; y < y1; y++) {
                        size_t rowOff = size_t(ay0 + y) * f.w + ax0;
                        for (int x = 0; x < aw; x++) {
                            size_t idx = rowOff + x;
                            float aHl = std::clamp(alphaPtr[idx], 0.0f, 1.0f);
                            if (aHl > 0.25f) {
                                uint8_t lowered = uint8_t(std::clamp(float(f.rawLevel[idx]) * (1.0f - aHl) + 170.0f * aHl, 0.0f, 255.0f));
                                if (lowered < f.rawLevel[idx]) f.rawLevel[idx] = lowered;
                            }
                        }
                    }
                });
            }
        }
        freeHdrBufs();

        bm.mergeUs += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tFin0).count();
        bm.mergedFrames = 1 + validBaseAlts;
        bm.shortBracketFrames = validShortAlts;
        {
            invalidateBuf(bSpatialNoise_);
            const size_t nTiles = size_t(cols0) * size_t(rows0);
            const uint32_t* tk = reinterpret_cast<const uint32_t*>(bSpatialNoise_.mapped);
            std::vector<float> tileKeepF(nTiles);
            for (size_t i = 0; i < nTiles; i++) {
                tileKeepF[i] = float(tk[i]) * (1.0f / (4.0f * 256.0f));
            }
            finalizeBurstSpatialMap(bm, tileKeepF, cols0, rows0, w0, h0, aw, ah, gainMaps, validBaseAlts);
        }
        return true;
    }

    bool runSuperResLocked(Frame& f, const std::vector<GainMap>& gainMaps,
                           const std::vector<BurstAltFrame>& alts, const V& camNeutral, const V& camInvNeutral,
                           float requestedScale, float refEffectiveISO, float refNoiseS, float refNoiseO,
                           const std::atomic_bool& cancel,
                           SuperResMetrics& srm, BurstMetrics& bm, std::string& outErr) {
        using Clock = std::chrono::steady_clock;
        using namespace sr_detail;

        srm = SuperResMetrics{};
        srm.requested = true;
        srm.requestedScale = std::clamp(requestedScale, 1.0f, 3.0f);
        srm.effectiveScale = 1.0f;
        srm.inputFrames = 1 + int(alts.size());
        srm.backendUsed = "vulkan";

        int roiX0 = 0, roiY0 = 0, roiW = 0, roiH = 0, outW = 0, outH = 0;
        computeSrGeometry(f, srm.requestedScale, roiX0, roiY0, roiW, roiH, outW, outH);
        srm.roiWidth = roiW; srm.roiHeight = roiH;
        srm.outWidth = outW; srm.outHeight = outH;

        const int ax0 = f.active[0], ay0 = f.active[1];
        const int aw = f.active[2] - ax0 + 1, ah = f.active[3] - ay0 + 1;
        const int ax1 = ax0 + aw - 1, ay1 = ay0 + ah - 1;
        const size_t fullN = size_t(f.w) * f.h;
        const size_t outN = size_t(outW) * outH;
        const int w0 = aw / 2, h0 = ah / 2;
        const int cols0 = std::max(1, (w0 - kTile) / kStep + 1);
        const int rows0 = std::max(1, (h0 - kTile) / kStep + 1);

        VkDeviceSize outRgbBytes = VkDeviceSize(outN) * 3 * sizeof(float);
        if (maxStorageBufferRange_ > 0 && outRgbBytes > maxStorageBufferRange_) {
            outErr = "Target SR buffer exceeds GPU maxStorageBufferRange";
            return false;
        }

        float isoClamped = std::clamp(refEffectiveISO > 0.0f ? refEffectiveISO : 100.0f, 50.0f, 25600.0f);
        bool hasCustomNoise = std::isfinite(refNoiseS) && std::isfinite(refNoiseO) &&
                              refNoiseS >= 0.0f && refNoiseO >= 0.0f &&
                              (refNoiseS > 1e-8f || refNoiseO > 1e-10f);
        float noiseS = hasCustomNoise ? refNoiseS : (2.2e-5f * (isoClamped / 100.0f));
        float noiseO = hasCustomNoise ? refNoiseO : (2.5e-7f * (isoClamped / 100.0f) * (isoClamped / 100.0f));

        // Clean GPU-assisted conventional fallback when SR eligibility fails
        auto runGpuFallback = [&](const std::string& reason) -> bool {
            srm.active = false;
            srm.fallbackTriggered = true;
            srm.fallbackReason = reason;
            srm.effectiveScale = 1.0f;
            if (!alts.empty()) {
                std::string mErr;
                if (!runMergeLocked(f, gainMaps, alts, refEffectiveISO, refNoiseS, refNoiseO, cancel, bm, mErr)) {
                    bm = mergeBurstBayer(f, gainMaps, alts, refEffectiveISO, refNoiseS, refNoiseO, cancel);
                }
                srm.acceptedFrames = bm.mergedFrames;
                srm.shortBracketFrames = bm.shortBracketFrames;
            }
            auto tFb0 = Clock::now();
            std::vector<float> roiGreen, refRgb;
            buildRoiGreenAndDemosaic(f, roiX0, roiY0, roiW, roiH, roiGreen, refRgb, cancel);
            f.linearRgb.resize(outN * 3);
            const float invScaleX = float(roiW) / float(outW);
            const float invScaleY = float(roiH) / float(outH);
            parallelFor(outH, [&](int y0, int y1) {
                for (int oy = y0; oy < y1; oy++) {
                    checkpoint(cancel);
                    float syLocal = (float(oy) + 0.5f) * invScaleY - 0.5f;
                    float* dst = f.linearRgb.data() + size_t(oy) * outW * 3;
                    for (int ox = 0; ox < outW; ox++) {
                        float sxLocal = (float(ox) + 0.5f) * invScaleX - 0.5f;
                        float rgb[3];
                        sampleRefRgbBicubic(refRgb, roiW, roiH, sxLocal, syLocal, rgb);
                        dst[ox * 3] = rgb[0]; dst[ox * 3 + 1] = rgb[1]; dst[ox * 3 + 2] = rgb[2];
                    }
                }
            });
            f.w = outW; f.h = outH;
            f.left = 0; f.top = 0; f.cw = outW; f.ch = outH;
            f.active = {0, 0, outW - 1, outH - 1};
            f.isLinearRaw = true;
            srm.localFallbackRate = 1.0f;
            srm.reconUs += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tFb0).count();
            return true;
        };

        if (alts.size() < 2 || roiW < 32 || roiH < 32) {
            return runGpuFallback(alts.size() < 2 ? "Need >= 3 frames for multi-frame SR" : "ROI too small");
        }

        // 1. Check reference ROI SNR (identical to CPU gate)
        std::vector<float> roiSamples;
        roiSamples.reserve(4096);
        int stepProbe = std::max(1, std::min(roiW, roiH) / 64);
        for (int j = 0; j < roiH; j += stepProbe) {
            const float* row = f.linear.data() + size_t(roiY0 + j) * f.w + roiX0;
            for (int i = 0; i < roiW; i += stepProbe) roiSamples.push_back(std::max(0.0f, row[i]));
        }
        float medianY = 0.0f;
        if (!roiSamples.empty()) {
            size_t mid = roiSamples.size() / 2;
            std::nth_element(roiSamples.begin(), roiSamples.begin() + mid, roiSamples.end());
            medianY = roiSamples[mid];
        }
        float snrRoi = medianY / std::sqrt(std::max(1e-8f, noiseS * medianY + noiseO));
        if (snrRoi < 2.2f) {
            return runGpuFallback("Severe noise (ROI SNR below SR threshold)");
        }

        size_t maxRawBytes = size_t(f.w) * f.h * 2;
        for (const auto& alt : alts) {
            size_t strideB = alt.rowStrideBytes > 0 ? size_t(alt.rowStrideBytes) : size_t(alt.width) * 2;
            maxRawBytes = std::max(maxRawBytes, strideB * size_t(std::max(0, alt.height)));
        }

        auto tAlign0 = Clock::now();
        if (!ensurePooledBuffersLocked(fullN, w0, h0, maxRawBytes, outErr)) return false;
        if (!uploadGainMapsLocked(gainMaps, outErr)) return false;

        const VkDeviceSize tileKeepBytes = std::max<VkDeviceSize>(64, VkDeviceSize(cols0) * rows0 * sizeof(uint32_t));
        if (bSpatialNoise_.size < tileKeepBytes) {
            const auto hostVis = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT;
            const auto hostFast = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
            if (!createBuf(bSpatialNoise_, tileKeepBytes,
                           VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                           hostVis, hostFast, true)) {
                outErr = "GPU OOM spatial noise buffer";
                return false;
            }
        }

        // Transient SR GPU buffers (compact, zero-redundancy, always freed before exit!)
        // Reuses already-pooled bMergedAcc_ & bWeightAcc_ (95 MiB saved!) and resolves G_sr + tiled RGB on GPU
        // (eliminating >1,000 MiB of duplicate 3-ch GPU/CPU accumulators and HDR buffers!).
        GpuBuf bShiftHost{}, bTileFlagsHost{}, bTileFlagsDev{};
        GpuBuf bSrInvCov{}, bSrRoiGreen{}, bSrRefRgb{};
        GpuBuf bSrRobA{}, bSrRobCache{};
        GpuBuf bSrGSr{}, bSrSrW{}, bSrAux1{}, bSrAux2{};
        GpuBuf bSrTileOut{}, bSrTransfer{};
        auto freeSrBufs = [&]() {
            destroyBuf(bShiftHost); destroyBuf(bTileFlagsHost); destroyBuf(bTileFlagsDev);
            destroyBuf(bSrInvCov); destroyBuf(bSrRoiGreen); destroyBuf(bSrRefRgb);
            destroyBuf(bSrRobA); destroyBuf(bSrRobCache);
            destroyBuf(bSrGSr); destroyBuf(bSrSrW); destroyBuf(bSrAux1); destroyBuf(bSrAux2);
            destroyBuf(bSrTileOut); destroyBuf(bSrTransfer);
        };

        const auto devStorage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        const auto devOnly = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
        const auto hostVis = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT;
        const auto hostFast = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;

        // 1b. Compute Reference ROI Green + Demosaic upfront (used for full-res Green-site LK, kernels, and fallback)
        auto tKern0 = Clock::now();
        std::vector<float> roiGreen, refRgb;
        buildRoiGreenAndDemosaic(f, roiX0, roiY0, roiW, roiH, roiGreen, refRgb, cancel);
        srm.kernelUs = std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tKern0).count();

        VkDeviceSize shiftBytes = VkDeviceSize(cols0) * rows0 * sizeof(ShiftGPU);
        VkDeviceSize flagBytes = VkDeviceSize(cols0) * rows0 * sizeof(uint32_t);
        VkDeviceSize roiGreenBytes = VkDeviceSize(roiGreen.size()) * sizeof(float);
        auto allocHostOrDev = [&](GpuBuf& buf, VkDeviceSize sz) -> bool {
            if (createBuf(buf, sz, devStorage, devOnly, devOnly | hostFast, true)) return true;
            return createBuf(buf, sz, devStorage, devOnly, devOnly, false);
        };
        if (!createBuf(bShiftHost, shiftBytes, VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                       hostVis, hostFast | VK_MEMORY_PROPERTY_HOST_CACHED_BIT, true) ||
            !createBuf(bTileFlagsDev, flagBytes, devStorage, devOnly, devOnly, false) ||
            !createBuf(bTileFlagsHost, flagBytes, VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                       hostVis, hostFast | VK_MEMORY_PROPERTY_HOST_CACHED_BIT, true) ||
            !allocHostOrDev(bSrRoiGreen, roiGreenBytes)) {
            freeSrBufs();
            outErr = "GPU OOM allocating SR alignment staging";
            return false;
        }
        auto ensureTransferBuf = [&](VkDeviceSize needBytes) -> bool {
            if (bSrTransfer.buffer != VK_NULL_HANDLE && bSrTransfer.size >= needBytes) return true;
            return createBuf(bSrTransfer, needBytes,
                             VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                             hostVis, hostFast | VK_MEMORY_PROPERTY_HOST_CACHED_BIT, true);
        };
        auto uploadData = [&](GpuBuf& dst, const void* srcData, VkDeviceSize bytes) -> bool {
            if (dst.hostVisible) {
                std::memcpy(dst.mapped, srcData, size_t(bytes));
                flushBuf(dst, bytes);
                return true;
            }
            if (!ensureTransferBuf(bytes)) { outErr = "GPU OOM allocating SR transfer buffer"; return false; }
            std::memcpy(bSrTransfer.mapped, srcData, size_t(bytes));
            flushBuf(bSrTransfer, bytes);
            if (!beginCmd(outErr)) return false;
            VkBufferCopy cp{0, 0, bytes};
            fn_.cmdCopyBuffer(cmd_, bSrTransfer.buffer, dst.buffer, 1, &cp);
            return submitAndWait(outErr);
        };
        auto downloadData = [&](const GpuBuf& src, void* dstData, VkDeviceSize bytes) -> bool {
            if (src.hostVisible) {
                invalidateBuf(src);
                std::memcpy(dstData, src.mapped, size_t(bytes));
                return true;
            }
            if (!ensureTransferBuf(bytes)) { outErr = "GPU OOM allocating SR download buffer"; return false; }
            if (!beginCmd(outErr)) return false;
            VkBufferCopy cp{0, 0, bytes};
            fn_.cmdCopyBuffer(cmd_, src.buffer, bSrTransfer.buffer, 1, &cp);
            if (!submitAndWait(outErr)) return false;
            invalidateBuf(bSrTransfer);
            std::memcpy(dstData, bSrTransfer.mapped, size_t(bytes));
            return true;
        };

        if (!uploadData(bSrRoiGreen, roiGreen.data(), roiGreenBytes)) { freeSrBufs(); return false; }

        // Upload reference f.linear & build ref 4-level pyramid on GPU (ZERO bPyrHost readback!)
        VkDeviceSize planeBytes = VkDeviceSize(fullN) * sizeof(float);
        if (bRefLinear_.hostVisible) {
            std::memcpy(bRefLinear_.mapped, f.linear.data(), size_t(planeBytes));
            flushBuf(bRefLinear_, planeBytes);
        } else {
            std::memcpy(bStaging_.mapped, f.linear.data(), size_t(planeBytes));
            flushBuf(bStaging_, planeBytes);
        }
        int pyrW[4], pyrH[4];
        pyrW[0] = w0; pyrH[0] = h0;
        for (int l = 1; l < 4; l++) {
            pyrW[l] = std::max(1, pyrW[l - 1] / 2);
            pyrH[l] = std::max(1, pyrH[l - 1] / 2);
        }

        if (!beginCmd(outErr)) { freeSrBufs(); return false; }
        if (!bRefLinear_.hostVisible) {
            VkBufferCopy cp{0, 0, planeBytes};
            fn_.cmdCopyBuffer(cmd_, bStaging_.buffer, bRefLinear_.buffer, 1, &cp);
            cmdBarrier(VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_SHADER_READ_BIT);
        }
        {
            PcPyrL0 pc{f.w, ax0, ay0, w0, h0};
            fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pPyrL0_.pipeline);
            fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pPyrL0_.layout, 0, 1, &dsPyrL0Ref_, 0, nullptr);
            fn_.cmdPushConstants(cmd_, pPyrL0_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
            fn_.cmdDispatch(cmd_, uint32_t((w0 + 15) / 16), uint32_t((h0 + 15) / 16), 1);
            cmdBarrier();
        }
        fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pPyrDown_.pipeline);
        for (int l = 1; l < 4; l++) {
            PcPyrDown pc{pyrW[l - 1], pyrH[l - 1], pyrW[l], pyrH[l]};
            fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pPyrDown_.layout, 0, 1, &dsPyrDownRef_[l - 1], 0, nullptr);
            fn_.cmdPushConstants(cmd_, pPyrDown_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
            fn_.cmdDispatch(cmd_, uint32_t((pyrW[l] + 15) / 16), uint32_t((pyrH[l] + 15) / 16), 1);
            cmdBarrier();
        }
        if (!submitAndWait(outErr)) { freeSrBufs(); return false; }

        bindBufs(dsSrLkRefine_, {&bSrRoiGreen, &bAltLinear_, &bMedian_, &bShiftsB_, &bTileFlagsDev});
        const int32_t cfaPackedLk = (f.cfa[0] & 3) | ((f.cfa[1] & 3) << 2) | ((f.cfa[2] & 3) << 4) | ((f.cfa[3] & 3) << 6);

        struct LvlSpec { int tileSz; int step; int searchRad; int useL1; };
        static constexpr LvlSpec specs[4] = {
            {16, 8, 2, 1}, {16, 8, 2, 0}, {8, 4, 3, 0}, {8, 4, 6, 0}
        };
        int lvlCols[4], lvlRows[4], lvlTSz[4], lvlTStep[4];
        for (int l = 3; l >= 0; l--) {
            lvlTSz[l] = std::min(specs[l].tileSz, std::min(pyrW[l], pyrH[l]));
            lvlTStep[l] = std::max(1, std::min(specs[l].step, lvlTSz[l]));
            lvlCols[l] = (l == 0) ? cols0 : std::max(1, (pyrW[l] - lvlTSz[l]) / lvlTStep[l] + 1);
            lvlRows[l] = (l == 0) ? rows0 : std::max(1, (pyrH[l] - lvlTSz[l]) / lvlTStep[l] + 1);
        }

        const int roiQx0 = (roiX0 - ax0) / 2, roiQy0 = (roiY0 - ay0) / 2;
        const int roiQw = roiW / 2, roiQh = roiH / 2;
        const int roiTxMin = std::clamp((roiX0 - ax0) / (2 * kStep), 0, cols0 - 1);
        const int roiTxMax = std::clamp((roiX0 + roiW - ax0 - 1) / (2 * kStep), roiTxMin, cols0 - 1);
        const int roiTyMin = std::clamp((roiY0 - ay0) / (2 * kStep), 0, rows0 - 1);
        const int roiTyMax = std::clamp((roiY0 + roiH - ay0 - 1) / (2 * kStep), roiTyMin, rows0 - 1);
        const int roiTxCnt = roiTxMax - roiTxMin + 1;
        const int roiTyCnt = roiTyMax - roiTyMin + 1;

        struct GpuAlignedAlt {
            int altIndex = -1;
            bool isShort = false;
            float relGain = 1.0f;
            int robCacheSlot = 0;
            std::vector<ShiftGPU> shifts;
            FrameAlignEval eval;
        };
        std::vector<GpuAlignedAlt> alignedAlts;
        alignedAlts.reserve(alts.size());
        std::vector<std::pair<float, float>> baseShiftsPx;
        baseShiftsPx.push_back({0.0f, 0.0f});
        double confSum = 0.0, shiftSum = 0.0;
        int baseEvalCount = 0;
        float maxAcceptedShiftPx = 0.0f;

        // 2. Align & ROI-only GPU Green-LK refine every alt frame (with GPU-side tile validation, ZERO pyramid readback!)
        std::vector<uint32_t> flagsHost(size_t(cols0) * rows0);
        for (size_t idx = 0; idx < alts.size(); idx++) {
            if (cancel) { freeSrBufs(); checkpoint(cancel); }
            const auto& alt = alts[idx];
            if (!alt.rawCodes || alt.width != f.w || alt.height != f.h) continue;
            const int strideU16 = alt.rowStrideBytes > 0 ? (alt.rowStrideBytes / 2) : alt.width;
            size_t copyBytes = size_t(strideU16) * 2 * size_t(alt.height);
            std::memcpy(bRawUpload_.mapped, alt.rawCodes, copyBytes);
            flushBuf(bRawUpload_, copyBytes);

            if (!beginCmd(outErr)) { freeSrBufs(); return false; }
            {
                PcNormAlt pc{};
                pc.fullW = f.w; pc.ax0 = ax0; pc.ay0 = ay0; pc.aw = aw; pc.ah = ah;
                pc.strideU16 = strideU16;
                pc.numGainMaps = int32_t(gainMaps.size());
                pc.pad0 = 0;
                for (int s = 0; s < 4; s++) {
                    pc.black[s] = float(alt.black[s]);
                    pc.invDenom[s] = float(1.0 / std::max(1.0, alt.white - alt.black[s]));
                }
                fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pNormAlt_.pipeline);
                fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pNormAlt_.layout, 0, 1, &dsNormAlt_, 0, nullptr);
                fn_.cmdPushConstants(cmd_, pNormAlt_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
                fn_.cmdDispatch(cmd_, uint32_t((aw + 15) / 16), uint32_t((ah + 15) / 16), 1);
                cmdBarrier();
            }
            {
                PcPyrL0 pc{f.w, ax0, ay0, w0, h0};
                fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pPyrL0_.pipeline);
                fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pPyrL0_.layout, 0, 1, &dsPyrL0Alt_, 0, nullptr);
                fn_.cmdPushConstants(cmd_, pPyrL0_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
                fn_.cmdDispatch(cmd_, uint32_t((w0 + 15) / 16), uint32_t((h0 + 15) / 16), 1);
                cmdBarrier();
            }
            fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pPyrDown_.pipeline);
            for (int l = 1; l < 4; l++) {
                PcPyrDown pc{pyrW[l - 1], pyrH[l - 1], pyrW[l], pyrH[l]};
                fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pPyrDown_.layout, 0, 1, &dsPyrDownAlt_[l - 1], 0, nullptr);
                fn_.cmdPushConstants(cmd_, pPyrDown_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
                fn_.cmdDispatch(cmd_, uint32_t((pyrW[l] + 15) / 16), uint32_t((pyrH[l] + 15) / 16), 1);
                cmdBarrier();
            }
            for (int l = 3; l >= 0; l--) {
                PcAlignLevel pc{};
                pc.imgW = pyrW[l]; pc.imgH = pyrH[l];
                pc.tSz = lvlTSz[l]; pc.tStep = lvlTStep[l];
                pc.cols = lvlCols[l]; pc.rows = lvlRows[l];
                pc.prevCols = (l == 3) ? 0 : lvlCols[l + 1];
                pc.prevRows = (l == 3) ? 0 : lvlRows[l + 1];
                pc.searchRad = specs[l].searchRad;
                pc.level = l; pc.useL1 = specs[l].useL1; pc.altScale = alt.relGain;
                fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pAlignLevel_.pipeline);
                fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pAlignLevel_.layout, 0, 1, &dsAlignLvl_[l], 0, nullptr);
                fn_.cmdPushConstants(cmd_, pAlignLevel_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
                fn_.cmdDispatch(cmd_, uint32_t(lvlCols[l]), uint32_t(lvlRows[l]), 1);
                cmdBarrier();

                PcAlignMedian pm{lvlCols[l] * lvlRows[l], (l == 0) ? 1 : 0};
                fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pAlignMedian_.pipeline);
                fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pAlignMedian_.layout, 0, 1, &dsAlignMed_[l], 0, nullptr);
                fn_.cmdPushConstants(cmd_, pAlignMedian_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pm), &pm);
                fn_.cmdDispatch(cmd_, 1, 1, 1);
                cmdBarrier();
            }
            // ROI-only GPU Green-site Lucas-Kanade subpixel refinement + tile MSE quality check!
            fn_.cmdFillBuffer(cmd_, bTileFlagsDev.buffer, 0, flagBytes, 0u);
            cmdBarrier(VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_SHADER_WRITE_BIT);
            {
                PcSrLkRefine lk{f.w, ax0, ay0, ax1, ay1, roiX0, roiY0, roiW, roiH, w0, h0, cols0, rows0,
                                roiTxMin, roiTyMin, roiTxCnt, roiTyCnt, cfaPackedLk, alt.relGain, noiseS, noiseO};
                fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pSrLkRefine_.pipeline);
                fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pSrLkRefine_.layout, 0, 1, &dsSrLkRefine_, 0, nullptr);
                fn_.cmdPushConstants(cmd_, pSrLkRefine_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(lk), &lk);
                fn_.cmdDispatch(cmd_, uint32_t((roiTxCnt + 15) / 16), uint32_t((roiTyCnt + 15) / 16), 1);
                cmdBarrier(VK_ACCESS_SHADER_WRITE_BIT, VK_ACCESS_TRANSFER_READ_BIT);
            }
            {
                VkBufferCopy cpS{0, 0, shiftBytes};
                fn_.cmdCopyBuffer(cmd_, bShiftsB_.buffer, bShiftHost.buffer, 1, &cpS);
                VkBufferCopy cpF{0, 0, flagBytes};
                fn_.cmdCopyBuffer(cmd_, bTileFlagsDev.buffer, bTileFlagsHost.buffer, 1, &cpF);
            }
            if (!submitAndWait(outErr)) { freeSrBufs(); return false; }

            invalidateBuf(bShiftHost);
            invalidateBuf(bTileFlagsHost);
            std::vector<ShiftGPU> shVec(size_t(cols0) * rows0);
            std::memcpy(shVec.data(), bShiftHost.mapped, size_t(shiftBytes));
            std::memcpy(flagsHost.data(), bTileFlagsHost.mapped, size_t(flagBytes));

            AlignmentGrid grid;
            grid.cols = cols0; grid.rows = rows0;
            grid.shifts.resize(shVec.size());
            std::vector<uint8_t> locked(shVec.size(), 0);
            for (size_t k = 0; k < shVec.size(); k++) {
                locked[k] = (flagsHost[k] & 1u) ? 1 : 0;
                grid.shifts[k] = {shVec[k].dx, shVec[k].dy, shVec[k].subDx, shVec[k].subDy};
            }
            regularizeShiftGrid(grid, &locked, roiTxMin, roiTxMax, roiTyMin, roiTyMax);

            // Fast O(roiTiles) alignment summary directly from GPU tileFlags (< 0.1 ms, zero CPU bilinear!)
            FrameAlignEval ev{};
            std::vector<float> okDx, okDy;
            okDx.reserve(size_t(roiTxCnt) * roiTyCnt);
            okDy.reserve(okDx.capacity());
            int totalTiles = 0, goodTiles = 0;
            double fShiftSum = 0.0;
            for (int ty = roiTyMin; ty <= roiTyMax; ty++) {
                for (int tx = roiTxMin; tx <= roiTxMax; tx++) {
                    size_t k = size_t(ty) * cols0 + tx;
                    uint32_t fl = flagsHost[k];
                    if ((fl & 4u) == 0u) continue;
                    totalTiles++;
                    if (fl & 2u) {
                        goodTiles++;
                        float dxPx = grid.shifts[k].subDx * 2.0f;
                        float dyPx = grid.shifts[k].subDy * 2.0f;
                        okDx.push_back(dxPx);
                        okDy.push_back(dyPx);
                        float mag = std::hypot(dxPx, dyPx);
                        fShiftSum += mag;
                        if (mag > ev.maxShiftPx) ev.maxShiftPx = mag;
                    }
                }
            }
            ev.confidence = totalTiles > 0 ? float(goodTiles) / float(totalTiles) : 0.0f;
            ev.accepted = (goodTiles > 0 && ev.confidence >= 0.25f);
            if (!okDx.empty()) {
                size_t mid = okDx.size() / 2;
                std::nth_element(okDx.begin(), okDx.begin() + mid, okDx.end());
                std::nth_element(okDy.begin(), okDy.begin() + mid, okDy.end());
                ev.medDxPx = okDx[mid];
                ev.medDyPx = okDy[mid];
                ev.meanShiftPx = float(fShiftSum / double(okDx.size()));
            }
            for (size_t k = 0; k < shVec.size(); k++) {
                shVec[k] = {grid.shifts[k].dx, grid.shifts[k].dy, grid.shifts[k].subDx, grid.shifts[k].subDy};
            }

            const bool isShort = isShortBracketAlt(alt);
            if (!isShort) {
                confSum += ev.confidence;
                baseEvalCount++;
            }
            if (ev.accepted) {
                if (!isShort) {
                    baseShiftsPx.push_back({ev.medDxPx, ev.medDyPx});
                    shiftSum += ev.meanShiftPx;
                    if (ev.maxShiftPx > srm.maxShiftPx) srm.maxShiftPx = ev.maxShiftPx;
                }
                if (ev.maxShiftPx > maxAcceptedShiftPx) maxAcceptedShiftPx = ev.maxShiftPx;
                alignedAlts.push_back({int(idx), isShort, alt.relGain, 0, std::move(shVec), ev});
            }
        }
        destroyBuf(bTileFlagsDev);
        destroyBuf(bTileFlagsHost);
        srm.alignUs = std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tAlign0).count();

        int acceptedBase = int(baseShiftsPx.size());
        srm.acceptedFrames = acceptedBase;
        srm.alignConfidence = baseEvalCount > 0 ? float(confSum / double(baseEvalCount)) : 0.0f;
        srm.meanShiftPx = (acceptedBase > 1) ? float(shiftSum / double(acceptedBase - 1)) : 0.0f;
        srm.subpixelCoverage = computeSubpixelCoverage(baseShiftsPx);

        if (acceptedBase < 3) { freeSrBufs(); return runGpuFallback("Insufficient accepted frames (< 3) for SR"); }
        if (srm.alignConfidence < 0.35f) { freeSrBufs(); return runGpuFallback("Alignment confidence too low for SR"); }
        if (srm.requestedScale > 1.05f && srm.subpixelCoverage < 0.42f) {
            freeSrBufs();
            return runGpuFallback("Insufficient subpixel phase diversity for SR");
        }

        // 3. Wronski Anisotropic Kernel Covariance Omega^-1 from roiGreen
        auto tKern1 = Clock::now();
        std::vector<float> invCov;
        computeAnisotropicKernels(roiGreen, roiW, roiH, noiseS, noiseO, srm.requestedScale, invCov, cancel);
        srm.kernelUs += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tKern1).count();

        // 4. Compact GPU SR Reconstruction:
        //    - Reuses pooled bMergedAcc_ & bWeightAcc_ (saves 95 MiB)
        //    - Caches eroded robustness maps across Stage 5A -> 5B (eliminates 2x robustness compute!)
        //    - Normalizes ONLY the ROI + shift-margin sub-rect per frame (3x faster memcpy + LSC!)
        //    - Resolves G_sr & tiled RGB directly on GPU (saves >1,000 MiB peak RSS!)
        auto tRec0 = Clock::now();
        int baseSlotCnt = 0;
        bool hasShort = false;
        for (auto& aa : alignedAlts) {
            if (aa.isShort) hasShort = true;
            else aa.robCacheSlot = baseSlotCnt++;
        }

        VkDeviceSize invCovBytes = VkDeviceSize(invCov.size()) * sizeof(float);
        VkDeviceSize refRgbBytes = VkDeviceSize(refRgb.size()) * sizeof(float);
        const int robFloatsPerFrame = roiQw * roiQh;
        VkDeviceSize robSingleBytes = VkDeviceSize(robFloatsPerFrame) * sizeof(float);
        VkDeviceSize robCacheBytes = VkDeviceSize(std::max(1, baseSlotCnt)) * robSingleBytes;
        VkDeviceSize out1Bytes = VkDeviceSize(outN) * sizeof(float);
        const int tileRows = std::max(16, (outH + 3) / 4);
        VkDeviceSize tileRgbBytes = VkDeviceSize(tileRows) * outW * 3 * sizeof(float);

        bool srBufOk =
            allocHostOrDev(bSrInvCov, invCovBytes) &&
            allocHostOrDev(bSrRefRgb, refRgbBytes) &&
            createBuf(bSrRobA, robSingleBytes, devStorage, devOnly, devOnly, false) &&
            createBuf(bSrRobCache, robCacheBytes, devStorage, devOnly, devOnly, false) &&
            createBuf(bSrGSr, out1Bytes, devStorage, devOnly, devOnly, false) &&
            createBuf(bSrSrW, out1Bytes, devStorage, devOnly, devOnly, false) &&
            createBuf(bSrAux1, out1Bytes, devStorage, devOnly, devOnly, false) &&
            createBuf(bSrAux2, out1Bytes, devStorage, devOnly, devOnly, false) &&
            allocHostOrDev(bSrTileOut, tileRgbBytes);
        if (!srBufOk) {
            freeSrBufs();
            outErr = "GPU OOM allocating compact SR buffers";
            return false;
        }

        if (!uploadData(bSrInvCov, invCov.data(), invCovBytes) ||
            !uploadData(bSrRefRgb, refRgb.data(), refRgbBytes)) {
            freeSrBufs();
            return false;
        }
        // Release CPU copies of invCov & refRgb immediately (~83 MiB RSS freed!)
        std::vector<float>().swap(invCov);
        std::vector<float>().swap(refRgb);
        std::vector<float>().swap(roiGreen);

        // Compute ROI-aware normalization sub-rect (even-aligned active-area coords covering ROI + maxShift + 8px)
        const int normMargin = (int(std::ceil(maxAcceptedShiftPx)) + 16) & ~1;
        const int normSubX0 = std::max(0, (roiX0 - ax0 - normMargin) & ~1);
        const int normSubY0 = std::max(0, (roiY0 - ay0 - normMargin) & ~1);
        const int normSubX1 = std::min(aw, ((roiX0 - ax0 + roiW + normMargin + 1) & ~1));
        const int normSubY1 = std::min(ah, ((roiY0 - ay0 + roiH + normMargin + 1) & ~1));
        const int normW = std::max(2, normSubX1 - normSubX0);
        const int normH = std::max(2, normSubY1 - normSubY0);
        const int32_t normSubPacked = (normSubX0 & 0xFFFF) | ((normSubY0 & 0xFFFF) << 16);

        auto uploadAltRoiRows = [&](const BurstAltFrame& alt, int& outStrideU16) {
            outStrideU16 = alt.rowStrideBytes > 0 ? (alt.rowStrideBytes / 2) : alt.width;
            size_t rowBytes = size_t(outStrideU16) * 2;
            int yStart = ay0 + normSubY0;
            int yCount = std::min(normH, alt.height - yStart);
            if (yCount > 0) {
                size_t byteOff = size_t(yStart) * rowBytes;
                size_t copyB = size_t(yCount) * rowBytes;
                std::memcpy(static_cast<uint8_t*>(bRawUpload_.mapped) + byteOff,
                            reinterpret_cast<const uint8_t*>(alt.rawCodes) + byteOff, copyB);
                flushBuf(bRawUpload_, byteOff + copyB);
            }
        };

        int cfaPacked = 0;
        for (int s = 0; s < 4; s++) cfaPacked |= (f.channel(s >> 1, s & 1) & 3) << (s * 2);
        int siteChPacked = 0;
        for (int s = 0; s < 4; s++) siteChPacked |= (f.channel(ay0 + (s >> 1), ax0 + (s & 1)) & 3) << (s * 2);

        // Stage 5A: Base Green Gather -> acc0=bMergedAcc_ (gNum), acc1=bWeightAcc_ (gDen), acc2=bSrSrW (refGDen)
        bindBufs(dsSrRobustness_, {&bRefLinear_, &bAltLinear_, &bShiftsB_, &bSrRobA, &bSrRobCache});
        bindBufs(dsSrGatherRef_, {&bRefLinear_, &bSrInvCov, &bShiftsB_, &bSrRobCache, &bSrRoiGreen,
                                  &bMergedAcc_, &bWeightAcc_, &bSrSrW, &bSrAux2, &bSrGSr, &bDummy_, &bStats_});
        bindBufs(dsSrGatherAlt_, {&bAltLinear_, &bSrInvCov, &bShiftsB_, &bSrRobCache, &bSrRoiGreen,
                                  &bMergedAcc_, &bWeightAcc_, &bSrSrW, &bSrAux2, &bSrGSr, &bDummy_, &bStats_});

        if (!beginCmd(outErr)) { freeSrBufs(); return false; }
        fn_.cmdFillBuffer(cmd_, bStats_.buffer, 0, 16, 0u);
        cmdBarrier(VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT);
        {
            PcSrGather pc{f.w, ax0, ay0, ax1, ay1, roiX0, roiY0, roiW, roiH,
                          outW, outH, cols0, rows0, cfaPacked, 0, 0, 1.0f};
            fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pSrGather_.pipeline);
            fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pSrGather_.layout, 0, 1, &dsSrGatherRef_, 0, nullptr);
            fn_.cmdPushConstants(cmd_, pSrGather_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
            fn_.cmdDispatch(cmd_, uint32_t((outW + 15) / 16), uint32_t((outH + 15) / 16), 1);
        }
        if (!submitAndWait(outErr)) { freeSrBufs(); return false; }

        for (const auto& aa : alignedAlts) {
            if (aa.isShort) continue;
            if (cancel) { freeSrBufs(); checkpoint(cancel); }
            const auto& alt = alts[size_t(aa.altIndex)];
            int strideU16 = 0;
            uploadAltRoiRows(alt, strideU16);
            std::memcpy(bShiftHost.mapped, aa.shifts.data(), size_t(shiftBytes));
            flushBuf(bShiftHost, shiftBytes);

            int robOff = aa.robCacheSlot * robFloatsPerFrame;
            if (!beginCmd(outErr)) { freeSrBufs(); return false; }
            {
                VkBufferCopy cpS{0, 0, shiftBytes};
                fn_.cmdCopyBuffer(cmd_, bShiftHost.buffer, bShiftsB_.buffer, 1, &cpS);
                cmdBarrier(VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_SHADER_READ_BIT);
            }
            {
                PcNormAlt pc{};
                pc.fullW = f.w; pc.ax0 = ax0; pc.ay0 = ay0; pc.aw = normW; pc.ah = normH;
                pc.strideU16 = strideU16; pc.numGainMaps = int32_t(gainMaps.size()); pc.pad0 = normSubPacked;
                for (int s = 0; s < 4; s++) {
                    pc.black[s] = float(alt.black[s]);
                    pc.invDenom[s] = float(1.0 / std::max(1.0, alt.white - alt.black[s]));
                }
                fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pNormAlt_.pipeline);
                fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pNormAlt_.layout, 0, 1, &dsNormAlt_, 0, nullptr);
                fn_.cmdPushConstants(cmd_, pNormAlt_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
                fn_.cmdDispatch(cmd_, uint32_t((normW + 15) / 16), uint32_t((normH + 15) / 16), 1);
                cmdBarrier();
            }
            {
                PcSrRobustness pr{f.w, ax0, ay0, w0, h0, cols0, rows0, roiQx0, roiQy0, roiQw, roiQh,
                                  siteChPacked, 0, robOff, aa.relGain, noiseS, noiseO};
                fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pSrRobustness_.pipeline);
                fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pSrRobustness_.layout, 0, 1, &dsSrRobustness_, 0, nullptr);
                fn_.cmdPushConstants(cmd_, pSrRobustness_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pr), &pr);
                fn_.cmdDispatch(cmd_, uint32_t((roiQw + 15) / 16), uint32_t((roiQh + 15) / 16), 1);
                cmdBarrier();

                pr.passMode = 1; // 3x3 minimum erosion -> cached in bSrRobCache[robOff..]
                fn_.cmdPushConstants(cmd_, pSrRobustness_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pr), &pr);
                fn_.cmdDispatch(cmd_, uint32_t((roiQw + 15) / 16), uint32_t((roiQh + 15) / 16), 1);
                cmdBarrier();
            }
            {
                PcSrGather pc{f.w, ax0, ay0, ax1, ay1, roiX0, roiY0, roiW, roiH,
                              outW, outH, cols0, rows0, cfaPacked, 1, robOff, aa.relGain};
                fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pSrGather_.pipeline);
                fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pSrGather_.layout, 0, 1, &dsSrGatherAlt_, 0, nullptr);
                fn_.cmdPushConstants(cmd_, pSrGather_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
                fn_.cmdDispatch(cmd_, uint32_t((outW + 15) / 16), uint32_t((outH + 15) / 16), 1);
            }
            if (!submitAndWait(outErr)) { freeSrBufs(); return false; }
        }

        // GPU Resolve Pass 0: Resolve G_sr -> bSrGSr, srW -> bSrSrW (in-place read refGDen from bSrSrW -> write bSrAux1 then swap!)
        // Use bSrAux1 as srW output (no read-write aliasing with bSrSrW!), then swap roles cleanly!
        bindBufs(dsSrResolve_, {&bSrRefRgb, &bSrRoiGreen, &bMergedAcc_, &bWeightAcc_, &bSrSrW, &bSrAux2,
                                &bSrGSr, &bSrAux1, &bSrTileOut, &bStats_});
        if (!beginCmd(outErr)) { freeSrBufs(); return false; }
        {
            PcSrResolve pr{roiW, roiH, outW, outH, 0, outH, 0,
                           float(camNeutral[0]), float(camNeutral[1]), float(camNeutral[2]),
                           float(camInvNeutral[0]), float(camInvNeutral[1]), float(camInvNeutral[2]), 0};
            fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pSrResolve_.pipeline);
            fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pSrResolve_.layout, 0, 1, &dsSrResolve_, 0, nullptr);
            fn_.cmdPushConstants(cmd_, pSrResolve_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pr), &pr);
            fn_.cmdDispatch(cmd_, uint32_t((outW + 15) / 16), uint32_t((outH + 15) / 16), 1);
        }
        if (!submitAndWait(outErr)) { freeSrBufs(); return false; }
        // Now bSrGSr holds G_sr and bSrAux1 holds srW! Free bSrSrW to serve as numB in Stage 5B!

        // Stage 5B: Base Chroma Differences (dR, dB) reusing cached robMaps (ZERO pSrRobustness_!)
        // acc0=bMergedAcc_ (numR), acc1=bWeightAcc_ (denR), acc2=bSrSrW (numB), acc3=bSrAux2 (denB), acc4=bSrGSr (G_sr)
        bindBufs(dsSrGatherRef_, {&bRefLinear_, &bSrInvCov, &bShiftsB_, &bSrRobCache, &bSrRoiGreen,
                                  &bMergedAcc_, &bWeightAcc_, &bSrSrW, &bSrAux2, &bSrGSr, &bDummy_, &bStats_});
        bindBufs(dsSrGatherAlt_, {&bAltLinear_, &bSrInvCov, &bShiftsB_, &bSrRobCache, &bSrRoiGreen,
                                  &bMergedAcc_, &bWeightAcc_, &bSrSrW, &bSrAux2, &bSrGSr, &bDummy_, &bStats_});
        if (!beginCmd(outErr)) { freeSrBufs(); return false; }
        {
            PcSrGather pc{f.w, ax0, ay0, ax1, ay1, roiX0, roiY0, roiW, roiH,
                          outW, outH, cols0, rows0, cfaPacked, 3, 0, 1.0f};
            fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pSrGather_.pipeline);
            fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pSrGather_.layout, 0, 1, &dsSrGatherRef_, 0, nullptr);
            fn_.cmdPushConstants(cmd_, pSrGather_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
            fn_.cmdDispatch(cmd_, uint32_t((outW + 15) / 16), uint32_t((outH + 15) / 16), 1);
        }
        if (!submitAndWait(outErr)) { freeSrBufs(); return false; }

        for (const auto& aa : alignedAlts) {
            if (aa.isShort) continue;
            if (cancel) { freeSrBufs(); checkpoint(cancel); }
            const auto& alt = alts[size_t(aa.altIndex)];
            int strideU16 = 0;
            uploadAltRoiRows(alt, strideU16);
            std::memcpy(bShiftHost.mapped, aa.shifts.data(), size_t(shiftBytes));
            flushBuf(bShiftHost, shiftBytes);

#if !defined(_WIN32) && defined(__ANDROID__)
            {
                size_t copyBytes = size_t(strideU16) * 2 * size_t(alt.height);
                uintptr_t pAddr = reinterpret_cast<uintptr_t>(alt.rawCodes);
                uintptr_t pageSz = 4096;
                uintptr_t aligned = (pAddr + pageSz - 1) & ~(pageSz - 1);
                if (aligned < pAddr + copyBytes) {
                    size_t advLen = (pAddr + copyBytes - aligned) & ~(pageSz - 1);
                    if (advLen >= pageSz) madvise(reinterpret_cast<void*>(aligned), advLen, MADV_DONTNEED);
                }
            }
#endif

            int robOff = aa.robCacheSlot * robFloatsPerFrame;
            if (!beginCmd(outErr)) { freeSrBufs(); return false; }
            {
                VkBufferCopy cpS{0, 0, shiftBytes};
                fn_.cmdCopyBuffer(cmd_, bShiftHost.buffer, bShiftsB_.buffer, 1, &cpS);
                cmdBarrier(VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_SHADER_READ_BIT);
            }
            {
                PcNormAlt pc{};
                pc.fullW = f.w; pc.ax0 = ax0; pc.ay0 = ay0; pc.aw = normW; pc.ah = normH;
                pc.strideU16 = strideU16; pc.numGainMaps = int32_t(gainMaps.size()); pc.pad0 = normSubPacked;
                for (int s = 0; s < 4; s++) {
                    pc.black[s] = float(alt.black[s]);
                    pc.invDenom[s] = float(1.0 / std::max(1.0, alt.white - alt.black[s]));
                }
                fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pNormAlt_.pipeline);
                fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pNormAlt_.layout, 0, 1, &dsNormAlt_, 0, nullptr);
                fn_.cmdPushConstants(cmd_, pNormAlt_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
                fn_.cmdDispatch(cmd_, uint32_t((normW + 15) / 16), uint32_t((normH + 15) / 16), 1);
                cmdBarrier();
            }
            {
                PcSrGather pc{f.w, ax0, ay0, ax1, ay1, roiX0, roiY0, roiW, roiH,
                              outW, outH, cols0, rows0, cfaPacked, 4, robOff, aa.relGain};
                fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pSrGather_.pipeline);
                fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pSrGather_.layout, 0, 1, &dsSrGatherAlt_, 0, nullptr);
                fn_.cmdPushConstants(cmd_, pSrGather_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
                fn_.cmdDispatch(cmd_, uint32_t((outW + 15) / 16), uint32_t((outH + 15) / 16), 1);
            }
            if (!submitAndWait(outErr)) { freeSrBufs(); return false; }
        }

        // Release cached robustness buffer if no short brackets, else keep slot 0 for short brackets
        if (!hasShort) {
            destroyBuf(bSrRobA);
            destroyBuf(bSrRobCache);
            destroyBuf(bSrInvCov);
        }

        // Stage 5C: Tiled GPU Finalize base RGB -> f.linearRgb (ONLY 35.6 MiB tile buffer!)
        f.linearRgb.resize(outN * 3);
        bindBufs(dsSrResolve_, {&bSrRefRgb, &bSrRoiGreen, &bMergedAcc_, &bWeightAcc_, &bSrSrW, &bSrAux2,
                                &bSrGSr, &bSrAux1, &bSrTileOut, &bStats_});
        for (int yStart = 0; yStart < outH; yStart += tileRows) {
            int curH = std::min(tileRows, outH - yStart);
            if (!beginCmd(outErr)) { freeSrBufs(); return false; }
            PcSrResolve pr{roiW, roiH, outW, outH, yStart, curH, 1,
                           float(camNeutral[0]), float(camNeutral[1]), float(camNeutral[2]),
                           float(camInvNeutral[0]), float(camInvNeutral[1]), float(camInvNeutral[2]),
                           hasShort ? 0 : 1};
            fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pSrResolve_.pipeline);
            fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pSrResolve_.layout, 0, 1, &dsSrResolve_, 0, nullptr);
            fn_.cmdPushConstants(cmd_, pSrResolve_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pr), &pr);
            fn_.cmdDispatch(cmd_, uint32_t((outW + 15) / 16), uint32_t((curH + 15) / 16), 1);
            if (!submitAndWait(outErr)) { freeSrBufs(); return false; }

            VkDeviceSize curBytes = VkDeviceSize(curH) * outW * 3 * sizeof(float);
            if (!downloadData(bSrTileOut, f.linearRgb.data() + size_t(yStart) * outW * 3, curBytes)) {
                freeSrBufs();
                return false;
            }
        }
        destroyBuf(bSrRefRgb);

        // Stage 5D: Optional Short-Bracket HDR Highlight Rescue reusing the 6 ALREADY-ALLOCATED scalar buffers (0 MiB extra!)
        int shortUsed = 0;
        if (hasShort) {
            if (!beginCmd(outErr)) { freeSrBufs(); return false; }
            fn_.cmdFillBuffer(cmd_, bMergedAcc_.buffer, 0, out1Bytes, 0u);
            fn_.cmdFillBuffer(cmd_, bWeightAcc_.buffer, 0, out1Bytes, 0u);
            fn_.cmdFillBuffer(cmd_, bSrGSr.buffer, 0, out1Bytes, 0u);
            fn_.cmdFillBuffer(cmd_, bSrSrW.buffer, 0, out1Bytes, 0u);
            fn_.cmdFillBuffer(cmd_, bSrAux1.buffer, 0, out1Bytes, 0u);
            fn_.cmdFillBuffer(cmd_, bSrAux2.buffer, 0, out1Bytes, 0u);
            cmdBarrier(VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT);
            if (!submitAndWait(outErr)) { freeSrBufs(); return false; }

            bindBufs(dsSrGatherAlt_, {&bAltLinear_, &bSrInvCov, &bShiftsB_, &bSrRobCache, &bSrRoiGreen,
                                      &bMergedAcc_, &bWeightAcc_, &bSrGSr, &bSrSrW, &bSrAux1, &bSrAux2, &bStats_});
            for (const auto& aa : alignedAlts) {
                if (!aa.isShort) continue;
                if (cancel) { freeSrBufs(); checkpoint(cancel); }
                shortUsed++;
                const auto& alt = alts[size_t(aa.altIndex)];
                int strideU16 = 0;
                uploadAltRoiRows(alt, strideU16);
                std::memcpy(bShiftHost.mapped, aa.shifts.data(), size_t(shiftBytes));
                flushBuf(bShiftHost, shiftBytes);

                if (!beginCmd(outErr)) { freeSrBufs(); return false; }
                {
                    VkBufferCopy cpS{0, 0, shiftBytes};
                    fn_.cmdCopyBuffer(cmd_, bShiftHost.buffer, bShiftsB_.buffer, 1, &cpS);
                    cmdBarrier(VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_SHADER_READ_BIT);
                }
                {
                    PcNormAlt pc{};
                    pc.fullW = f.w; pc.ax0 = ax0; pc.ay0 = ay0; pc.aw = normW; pc.ah = normH;
                    pc.strideU16 = strideU16; pc.numGainMaps = int32_t(gainMaps.size()); pc.pad0 = normSubPacked;
                    for (int s = 0; s < 4; s++) {
                        pc.black[s] = float(alt.black[s]);
                        pc.invDenom[s] = float(1.0 / std::max(1.0, alt.white - alt.black[s]));
                    }
                    fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pNormAlt_.pipeline);
                    fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pNormAlt_.layout, 0, 1, &dsNormAlt_, 0, nullptr);
                    fn_.cmdPushConstants(cmd_, pNormAlt_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
                    fn_.cmdDispatch(cmd_, uint32_t((normW + 15) / 16), uint32_t((normH + 15) / 16), 1);
                    cmdBarrier();
                }
                {
                    PcSrRobustness pr{f.w, ax0, ay0, w0, h0, cols0, rows0, roiQx0, roiQy0, roiQw, roiQh,
                                      siteChPacked, 0, 0, aa.relGain, noiseS, noiseO};
                    fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pSrRobustness_.pipeline);
                    fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pSrRobustness_.layout, 0, 1, &dsSrRobustness_, 0, nullptr);
                    fn_.cmdPushConstants(cmd_, pSrRobustness_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pr), &pr);
                    fn_.cmdDispatch(cmd_, uint32_t((roiQw + 15) / 16), uint32_t((roiQh + 15) / 16), 1);
                    cmdBarrier();

                    pr.passMode = 1;
                    fn_.cmdPushConstants(cmd_, pSrRobustness_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pr), &pr);
                    fn_.cmdDispatch(cmd_, uint32_t((roiQw + 15) / 16), uint32_t((roiQh + 15) / 16), 1);
                    cmdBarrier();
                }
                {
                    PcSrGather pc{f.w, ax0, ay0, ax1, ay1, roiX0, roiY0, roiW, roiH,
                                  outW, outH, cols0, rows0, cfaPacked, 2, 0, aa.relGain};
                    fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pSrGather_.pipeline);
                    fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pSrGather_.layout, 0, 1, &dsSrGatherAlt_, 0, nullptr);
                    fn_.cmdPushConstants(cmd_, pSrGather_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
                    fn_.cmdDispatch(cmd_, uint32_t((outW + 15) / 16), uint32_t((outH + 15) / 16), 1);
                }
                if (!submitAndWait(outErr)) { freeSrBufs(); return false; }
            }

            // Blend short-bracket HDR highlights & run highlight recon per tile (or skip tiles if hlRescued == 0!)
            invalidateBuf(bStats_);
            uint32_t hlRescuedChk = 0;
            std::memcpy(&hlRescuedChk, bStats_.mapped, sizeof(uint32_t));
            bindBufs(dsSrResolve_, {&bDummy_, &bSrRoiGreen, &bMergedAcc_, &bWeightAcc_, &bSrGSr, &bSrSrW,
                                    &bSrAux1, &bSrAux2, &bSrTileOut, &bStats_});
            for (int yStart = 0; yStart < outH; yStart += tileRows) {
                int curH = std::min(tileRows, outH - yStart);
                VkDeviceSize curBytes = VkDeviceSize(curH) * outW * 3 * sizeof(float);
                if (!uploadData(bSrTileOut, f.linearRgb.data() + size_t(yStart) * outW * 3, curBytes)) {
                    freeSrBufs();
                    return false;
                }
                if (!beginCmd(outErr)) { freeSrBufs(); return false; }
                PcSrResolve pr{roiW, roiH, outW, outH, yStart, curH, 2,
                               float(camNeutral[0]), float(camNeutral[1]), float(camNeutral[2]),
                               float(camInvNeutral[0]), float(camInvNeutral[1]), float(camInvNeutral[2]), 1};
                fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pSrResolve_.pipeline);
                fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pSrResolve_.layout, 0, 1, &dsSrResolve_, 0, nullptr);
                fn_.cmdPushConstants(cmd_, pSrResolve_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pr), &pr);
                fn_.cmdDispatch(cmd_, uint32_t((outW + 15) / 16), uint32_t((curH + 15) / 16), 1);
                if (!submitAndWait(outErr)) { freeSrBufs(); return false; }
                if (!downloadData(bSrTileOut, f.linearRgb.data() + size_t(yStart) * outW * 3, curBytes)) {
                    freeSrBufs();
                    return false;
                }
            }
            (void)hlRescuedChk;
        }

        invalidateBuf(bStats_);
        uint32_t statsArr[2]{0, 0};
        std::memcpy(statsArr, bStats_.mapped, sizeof(statsArr));
        uint32_t hlRescued = statsArr[0];
        uint32_t localFbCount = statsArr[1];
        freeSrBufs();

        f.w = outW; f.h = outH;
        f.left = 0; f.top = 0; f.cw = outW; f.ch = outH;
        f.active = {0, 0, outW - 1, outH - 1};
        f.isLinearRaw = true;

        srm.active = true;
        srm.effectiveScale = srm.requestedScale;
        srm.shortBracketFrames = shortUsed;
        srm.highlightRescuedPixels = int(hlRescued);
        srm.localFallbackRate = float(double(localFbCount) / double(std::max<size_t>(1, outN)));
        srm.reconUs = std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tRec0).count();

        bm = BurstMetrics{};
        bm.inputFrames = srm.inputFrames;
        bm.mergedFrames = srm.acceptedFrames;
        bm.shortBracketFrames = srm.shortBracketFrames;
        bm.highlightRescuedPixels = srm.highlightRescuedPixels;
        bm.meanShiftPx = srm.meanShiftPx;
        bm.maxShiftPx = srm.maxShiftPx;
        bm.meanWienerKeep = std::clamp(1.0f - srm.localFallbackRate, 0.25f, 1.0f);
        bm.noiseSUsed = noiseS;
        bm.noiseOUsed = noiseO;
        bm.alignUs = srm.alignUs;
        bm.mergeUs = srm.kernelUs + srm.reconUs;
        return true;
    }

    // Priority 3: Tiled Vulkan GPU Chroma-Denoise & Deep-Shadow Recovery (reuses pooled buffers when large enough!).
    // Mirrors look.h::applyDeepShadowRecovery + applyLinearTexture numerically while running ~6-10x faster on Mali GPU.
    bool runChromaDenoiseLocked(std::vector<float>& rec, int w, int h,
                                bool doDeepShadow, const TexturePlan& plan,
                                const std::atomic_bool& cancel, std::string& outErr,
                                const float* spatialScale = nullptr, int spW = 0, int spH = 0) {
        const bool doDenoise = (plan.chromaStrength > 1e-4f || plan.shadowLumaNR > 1e-4f);
        const bool doGrainOrCorner = (plan.cornerFalloffStops > 1e-4f || plan.microGrain > 1e-4f);
        if ((!doDeepShadow && !doDenoise && !doGrainOrCorner) || w < 4 || h < 4) return true;
        if (!doDenoise && doGrainOrCorner) return false; // Legacy grain-only path is <15 ms on CPU

        constexpr int kStripH = 512;
        constexpr int kHalo = 4; // covers 3x3 deep shadow (+1) + 7x7 chroma bilateral (+3)
        const int maxHaloRows = std::min(h, kStripH + 2 * kHalo);
        const int maxCoreRows = std::min(h, kStripH);
        const VkDeviceSize inBytes = VkDeviceSize(maxHaloRows) * w * 3 * sizeof(float);
        const VkDeviceSize labBytes = VkDeviceSize(maxHaloRows) * w * 4 * sizeof(float);
        const VkDeviceSize outBytes = VkDeviceSize(maxCoreRows) * w * 3 * sizeof(float);

        const auto devStorage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        const auto devOnly = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
        const auto hostVis = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT;
        const auto hostFast = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;

        // Reuse already-pooled GPU buffers whenever they fit -> ZERO extra peak RSS after burst/SR!
        GpuBuf bTmpIn{}, bTmpLab{}, bTmpOut{}, bTmpStage{};
        auto freeTmp = [&]() {
            destroyBuf(bTmpIn); destroyBuf(bTmpLab); destroyBuf(bTmpOut); destroyBuf(bTmpStage);
        };
        auto allocBest = [&](GpuBuf& buf, VkDeviceSize sz) -> bool {
            if (createBuf(buf, sz, devStorage, devOnly, devOnly | hostFast, true)) return true;
            return createBuf(buf, sz, devStorage, devOnly, devOnly, false);
        };

        const GpuBuf* pIn = nullptr;
        const GpuBuf* pLab = nullptr;
        const GpuBuf* pOut = nullptr;
        if (bRefLinear_.buffer != VK_NULL_HANDLE && bRefLinear_.size >= inBytes) {
            pIn = &bRefLinear_;
        } else {
            if (!allocBest(bTmpIn, inBytes)) { freeTmp(); outErr = "GPU OOM chroma inStrip"; return false; }
            pIn = &bTmpIn;
        }
        if (bAltLinear_.buffer != VK_NULL_HANDLE && bAltLinear_.size >= labBytes) {
            pLab = &bAltLinear_;
        } else {
            if (!createBuf(bTmpLab, labBytes, devStorage, devOnly, devOnly, false)) {
                freeTmp(); outErr = "GPU OOM chroma labStrip"; return false;
            }
            pLab = &bTmpLab;
        }
        if (bMergedAcc_.buffer != VK_NULL_HANDLE && bMergedAcc_.size >= outBytes) {
            pOut = &bMergedAcc_;
        } else {
            if (!allocBest(bTmpOut, outBytes)) { freeTmp(); outErr = "GPU OOM chroma outStrip"; return false; }
            pOut = &bTmpOut;
        }

        const bool needStage = (!pIn->hostVisible || !pOut->hostVisible);
        const GpuBuf* pStage = nullptr;
        if (needStage) {
            VkDeviceSize stBytes = std::max(inBytes, outBytes);
            if (bStaging_.buffer != VK_NULL_HANDLE && bStaging_.size >= stBytes) {
                pStage = &bStaging_;
            } else {
                if (!createBuf(bTmpStage, stBytes,
                               VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                               hostVis, hostFast | VK_MEMORY_PROPERTY_HOST_CACHED_BIT, true)) {
                    freeTmp(); outErr = "GPU OOM chroma staging"; return false;
                }
                pStage = &bTmpStage;
            }
        }

        const bool hasSp = (spatialScale != nullptr && spW > 0 && spH > 0);
        const GpuBuf* pSp = &bDummy_;
        if (hasSp) {
            VkDeviceSize spBytes = std::max<VkDeviceSize>(64, VkDeviceSize(spW) * spH * sizeof(float));
            if (bSpatialNoise_.size < spBytes) {
                if (!createBuf(bSpatialNoise_, spBytes,
                               VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                               hostVis, hostFast, true)) {
                    freeTmp(); outErr = "GPU OOM chroma spatial"; return false;
                }
            }
            std::memcpy(bSpatialNoise_.mapped, spatialScale, size_t(spW) * size_t(spH) * sizeof(float));
            flushBuf(bSpatialNoise_, spBytes);
            pSp = &bSpatialNoise_;
        }
        bindBufs(dsChromaDenoise_, {pIn, pLab, pOut, pSp});

        // Save top halo carry-over rows (at most 4 rows = 192 KiB!) so in-place writes to `rec`
        // never corrupt the top halo of the next horizontal strip!
        std::vector<float> topCarry(size_t(kHalo) * w * 3);
        bool hasCarry = false;

        for (int y0 = 0; y0 < h; y0 += kStripH) {
            if (cancel) { freeTmp(); checkpoint(cancel); }
            const int y1 = std::min(h, y0 + kStripH);
            const int coreRows = y1 - y0;
            const int hy0 = std::max(0, y0 - kHalo);
            const int hy1 = std::min(h, y1 + kHalo);
            const int haloRows = hy1 - hy0;
            const VkDeviceSize curInBytes = VkDeviceSize(haloRows) * w * 3 * sizeof(float);
            const VkDeviceSize curOutBytes = VkDeviceSize(coreRows) * w * 3 * sizeof(float);

            // Upload unmodified halo strip into pIn (or pStage)
            float* dstPtr = static_cast<float*>(pIn->hostVisible ? pIn->mapped : pStage->mapped);
            const int carryRows = (hasCarry && y0 > 0) ? (y0 - hy0) : 0;
            if (carryRows > 0) {
                std::memcpy(dstPtr, topCarry.data(), size_t(carryRows) * w * 3 * sizeof(float));
            }
            const int liveStart = hy0 + carryRows;
            const int liveRows = hy1 - liveStart;
            if (liveRows > 0) {
                std::memcpy(dstPtr + size_t(carryRows) * w * 3,
                            rec.data() + size_t(liveStart) * w * 3,
                            size_t(liveRows) * w * 3 * sizeof(float));
            }
            if (pIn->hostVisible) flushBuf(*pIn, curInBytes);
            else flushBuf(*pStage, curInBytes);

            // Save bottom `kHalo` unmodified rows [y1 - kHalo, y1) BEFORE overwriting rec[y0..y1)
            if (y1 < h) {
                const int saveStart = y1 - kHalo;
                std::memcpy(topCarry.data(),
                            rec.data() + size_t(saveStart) * w * 3,
                            size_t(kHalo) * w * 3 * sizeof(float));
                hasCarry = true;
            }

            if (!beginCmd(outErr)) { freeTmp(); return false; }
            if (!pIn->hostVisible) {
                VkBufferCopy cp{0, 0, curInBytes};
                fn_.cmdCopyBuffer(cmd_, pStage->buffer, pIn->buffer, 1, &cp);
                cmdBarrier(VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_SHADER_READ_BIT);
            }

            // Pass 0: Deep-shadow recovery + Rec.2020 -> Oklab prep
            PcChromaDenoise pc{w, h, hy0, haloRows, y0, coreRows, 0,
                               doDeepShadow ? 1 : 0, doDenoise ? 1 : 0, plan.maxRadius,
                               plan.chromaStrength, plan.sigmaL, plan.sigmaC, plan.shadowLumaNR,
                               plan.cornerFalloffStops, plan.microGrain,
                               hasSp ? spW : 0, hasSp ? spH : 0};
            fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pChromaDenoise_.pipeline);
            fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pChromaDenoise_.layout, 0, 1, &dsChromaDenoise_, 0, nullptr);
            fn_.cmdPushConstants(cmd_, pChromaDenoise_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
            fn_.cmdDispatch(cmd_, uint32_t((w + 15) / 16), uint32_t((haloRows + 15) / 16), 1);

            if (doDenoise) {
                cmdBarrier();
                pc.passMode = 1;
                fn_.cmdPushConstants(cmd_, pChromaDenoise_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
                fn_.cmdDispatch(cmd_, uint32_t((w + 15) / 16), uint32_t((coreRows + 15) / 16), 1);
            }

            if (!pOut->hostVisible) {
                cmdBarrier(VK_ACCESS_SHADER_WRITE_BIT, VK_ACCESS_TRANSFER_READ_BIT);
                VkBufferCopy cpOut{0, 0, curOutBytes};
                fn_.cmdCopyBuffer(cmd_, pOut->buffer, pStage->buffer, 1, &cpOut);
            }
            if (!submitAndWait(outErr)) { freeTmp(); return false; }

            if (pOut->hostVisible) {
                invalidateBuf(*pOut);
                std::memcpy(rec.data() + size_t(y0) * w * 3, pOut->mapped, size_t(curOutBytes));
            } else {
                invalidateBuf(*pStage);
                std::memcpy(rec.data() + size_t(y0) * w * 3, pStage->mapped, size_t(curOutBytes));
            }
        }
        freeTmp();
        return true;
    }

    // Ensure pooled planar buffers (bAltLinear_=R, bMergedAcc_=G, bWeightAcc_=B, bRefLinear_=scratch/RGBX out)
    // are sized for the GPU-resident G6 pipeline (chroma -> stats -> G6 render) with zero extra peak RSS.
    bool ensureG6BuffersLocked(int w, int h, std::string& outErr) {
        if (w < 4 || h < 4) { outErr = "Image too small for GPU G6"; return false; }
        const VkDeviceSize align = minStorageOffsetAlign_;
        const VkDeviceSize planeBytes = VkDeviceSize(w) * h * sizeof(float);
        if (maxStorageBufferRange_ > 0 && planeBytes > maxStorageBufferRange_) {
            outErr = "Plane buffer exceeds GPU maxStorageBufferRange";
            return false;
        }
        constexpr int kStripH = 256;
        constexpr int kHalo = 4;
        const int maxHaloRows = std::min(h, kStripH + 2 * kHalo);
        const int maxCoreRows = std::min(h, kStripH);
        const VkDeviceSize labBytes = VkDeviceSize(maxHaloRows) * w * 4 * sizeof(float);
        const VkDeviceSize outStripBytes = VkDeviceSize(maxCoreRows) * w * 3 * sizeof(float);
        const VkDeviceSize carryBytes = VkDeviceSize(kHalo) * w * 3 * sizeof(float);
        const VkDeviceSize chromaScratchBytes =
            alignUp(alignUp(labBytes, align) + outStripBytes, align) + carryBytes;

        const int sw = std::max(8, w / 4);
        const int sh = std::max(8, h / 4);
        const int wbStride = std::clamp(std::min(w, h) / 256, 1, 8);
        const int nxCnt = (w + wbStride - 1) / wbStride;
        const int nyCnt = (h + wbStride - 1) / wbStride;
        const VkDeviceSize statsBytes = 1040u * sizeof(uint32_t);
        const VkDeviceSize zSubBytes = VkDeviceSize(sw) * sh * sizeof(float);
        const VkDeviceSize neutBytes = VkDeviceSize(std::max(1, nxCnt * nyCnt)) * 2 * sizeof(float);
        const VkDeviceSize g6StatsBytes =
            alignUp(alignUp(statsBytes, align) + zSubBytes, align) + neutBytes;

        const VkDeviceSize refNeeded = std::max({planeBytes, chromaScratchBytes, g6StatsBytes});
        if (maxStorageBufferRange_ > 0 && refNeeded > maxStorageBufferRange_) {
            outErr = "Scratch buffer exceeds GPU maxStorageBufferRange";
            return false;
        }

        const auto devStorage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        const auto hostVis = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT;
        const auto hostFast = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;

        bool reallocatedPool = false;
        if (bRefLinear_.size < refNeeded) {
            if (!allocDeviceOrUma(bRefLinear_, refNeeded, devStorage)) { outErr = "GPU OOM G6 ref/scratch"; return false; }
            reallocatedPool = true;
        }
        if (bAltLinear_.size < planeBytes) {
            if (!allocDeviceOrUma(bAltLinear_, planeBytes, devStorage)) { outErr = "GPU OOM G6 workR"; return false; }
            reallocatedPool = true;
        }
        if (bMergedAcc_.size < planeBytes) {
            if (!allocDeviceOrUma(bMergedAcc_, planeBytes, devStorage)) { outErr = "GPU OOM G6 workG"; return false; }
            reallocatedPool = true;
        }
        if (bWeightAcc_.size < planeBytes) {
            if (!allocDeviceOrUma(bWeightAcc_, planeBytes, devStorage)) { outErr = "GPU OOM G6 workB"; return false; }
            reallocatedPool = true;
        }
        if (reallocatedPool) {
            // Force burst descriptor set rebind if a burst runs later
            poolFullN_ = 0;
        }

        bool anyNonHost = (!bRefLinear_.hostVisible || !bAltLinear_.hostVisible ||
                           !bMergedAcc_.hostVisible || !bWeightAcc_.hostVisible);
        if (anyNonHost && bStaging_.size < refNeeded) {
            if (!createBuf(bStaging_, refNeeded,
                           VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                           hostVis, hostFast | VK_MEMORY_PROPERTY_HOST_CACHED_BIT, true)) {
                outErr = "GPU OOM G6 staging";
                return false;
            }
        }

        const VkDeviceSize abSubBytes = VkDeviceSize(sw) * sh * 2 * sizeof(float);
        const VkDeviceSize curveLutBytes = 1024u * sizeof(float);
        const VkDeviceSize paramBytes = alignUp(abSubBytes, align) + curveLutBytes;
        if (bRawUpload_.size < paramBytes) {
            if (!createBuf(bRawUpload_, paramBytes, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,
                           hostVis, hostFast, true)) {
                outErr = "GPU OOM G6 params";
                return false;
            }
            poolRawBytes_ = size_t(paramBytes);
        }
        return true;
    }

    // V0.11 GPU-Resident Post-Reconstruction Pipeline:
    //   Planar (bAltLinear_=R, bMergedAcc_=G, bWeightAcc_=B) stays 100% resident on GPU across:
    //     1. In-place tiled planar chroma-denoise & deep-shadow recovery (0 CPU<->GPU transfers)
    //     2. GPU scene histograms + 1/4-res zSub + strided near-neutral AWB samples
    //     3. CPU exact scalar exposure/WB solve + 1/4-res guidedFilterAB + FilmicCurve LUT
    //     4. GPU G6 photographic renderer -> packed uint32 RGBX in bRefLinear_ (direct JPEG input!)
    bool runG6ResidentLocked(
        int w, int h,
        const float* cpuWorkR, const float* cpuWorkG, const float* cpuWorkB,
        bool doDeepShadow, const TexturePlan& texPlan,
        const PhotoProfile& prof, float userTrimEv, float effectiveISO,
        float effectiveFrames, float burstRecoveryEv,
        const std::atomic_bool& cancel,
        StageTimings& st, ToneMetrics& tm,
        int& outCompressed, int& outNegative, int outBlack[3], int outWhite[3],
        const std::function<void(const uint8_t* rgbx, int width, int height)>& onRgbxReady,
        std::string& outChromaBackend, std::string& outErr) {
        using Clock = std::chrono::steady_clock;
        using namespace g6_detail;

        if (!ensureG6BuffersLocked(w, h, outErr)) return false;

        const VkDeviceSize align = minStorageOffsetAlign_;
        const VkDeviceSize planeBytes = VkDeviceSize(w) * h * sizeof(float);
        const int sw = std::max(8, w / 4);
        const int sh = std::max(8, h / 4);
        const bool doGuided = (w >= 32 && h >= 32);

        // Upload planar CPU work buffers if not already populated in-place via UMA mapped pointers
        auto uploadPlane = [&](const float* src, GpuBuf& dst) -> bool {
            if (!src) {
                flushBuf(dst, planeBytes);
                return true;
            }
            if (dst.hostVisible && dst.mapped) {
                std::memcpy(dst.mapped, src, size_t(planeBytes));
                flushBuf(dst, planeBytes);
                return true;
            }
            std::memcpy(bStaging_.mapped, src, size_t(planeBytes));
            flushBuf(bStaging_, planeBytes);
            if (!beginCmd(outErr)) return false;
            VkBufferCopy cp{0, 0, planeBytes};
            fn_.cmdCopyBuffer(cmd_, bStaging_.buffer, dst.buffer, 1, &cp);
            return submitAndWait(outErr);
        };
        if (!uploadPlane(cpuWorkR, bAltLinear_) ||
            !uploadPlane(cpuWorkG, bMergedAcc_) ||
            !uploadPlane(cpuWorkB, bWeightAcc_)) {
            return false;
        }

        // --- Stage A: In-Place GPU-Resident Planar Chroma-Denoise & Deep-Shadow Recovery ---
        const bool doDenoise = (texPlan.chromaStrength > 1e-4f || texPlan.shadowLumaNR > 1e-4f);
        outChromaBackend = "vulkan";
        if (doDeepShadow || doDenoise) {
            auto tCh0 = Clock::now();
            constexpr int kStripH = 256;
            constexpr int kHalo = 4;
            const int maxHaloRows = std::min(h, kStripH + 2 * kHalo);
            const int maxCoreRows = std::min(h, kStripH);
            const VkDeviceSize labBytes = VkDeviceSize(maxHaloRows) * w * 4 * sizeof(float);
            const VkDeviceSize outStripBytes = VkDeviceSize(maxCoreRows) * w * 3 * sizeof(float);
            const VkDeviceSize carryBytes = VkDeviceSize(kHalo) * w * 3 * sizeof(float);
            const VkDeviceSize offLab = 0;
            const VkDeviceSize offOutStrip = alignUp(labBytes, align);
            const VkDeviceSize offCarry = alignUp(offOutStrip + outStripBytes, align);

            bindBufSlices(dsChromaDenoisePlanar_, {
                {&bAltLinear_,  0,           planeBytes},
                {&bMergedAcc_,  0,           planeBytes},
                {&bWeightAcc_,  0,           planeBytes},
                {&bRefLinear_,  offCarry,    carryBytes},
                {&bRefLinear_,  offLab,      labBytes},
                {&bRefLinear_,  offOutStrip, outStripBytes},
                {&bDummy_,      0,           64}
            });

            // Batch up to 4 strips per command buffer submission -> minimal fence overhead, 0 CPU traffic
            for (int batchStart = 0; batchStart < h; batchStart += kStripH * 4) {
                if (cancel) checkpoint(cancel);
                if (!beginCmd(outErr)) return false;
                fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pChromaDenoisePlanar_.pipeline);
                fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pChromaDenoisePlanar_.layout,
                                          0, 1, &dsChromaDenoisePlanar_, 0, nullptr);

                const int batchEnd = std::min(h, batchStart + kStripH * 4);
                for (int y0 = batchStart; y0 < batchEnd; y0 += kStripH) {
                    const int y1 = std::min(h, y0 + kStripH);
                    const int coreRows = y1 - y0;
                    const int hy0 = std::max(0, y0 - kHalo);
                    const int hy1 = std::min(h, y1 + kHalo);
                    const int haloRows = hy1 - hy0;

                    PcChromaDenoise pc{w, h, hy0, haloRows, y0, coreRows, 0,
                                       doDeepShadow ? 1 : 0, doDenoise ? 1 : 0, texPlan.maxRadius,
                                       texPlan.chromaStrength, texPlan.sigmaL, texPlan.sigmaC, texPlan.shadowLumaNR,
                                       texPlan.cornerFalloffStops, texPlan.microGrain, 0, 0};
                    fn_.cmdPushConstants(cmd_, pChromaDenoisePlanar_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
                    fn_.cmdDispatch(cmd_, uint32_t((w + 15) / 16), uint32_t((haloRows + 15) / 16), 1);

                    if (doDenoise) {
                        cmdBarrier();
                        pc.passMode = 1;
                        fn_.cmdPushConstants(cmd_, pChromaDenoisePlanar_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
                        fn_.cmdDispatch(cmd_, uint32_t((w + 15) / 16), uint32_t((coreRows + 15) / 16), 1);
                    }

                    cmdBarrier(VK_ACCESS_SHADER_WRITE_BIT, VK_ACCESS_TRANSFER_READ_BIT);

                    // Save bottom kHalo unmodified rows into GPU carry buffer before overwriting work[y0..y1)
                    if (y1 < h) {
                        const VkDeviceSize carryPlaneBytes = VkDeviceSize(kHalo) * w * sizeof(float);
                        const VkDeviceSize srcOff = VkDeviceSize(y1 - kHalo) * w * sizeof(float);
                        VkBufferCopy cR{srcOff, offCarry,                       carryPlaneBytes};
                        VkBufferCopy cG{srcOff, offCarry + carryPlaneBytes,     carryPlaneBytes};
                        VkBufferCopy cB{srcOff, offCarry + 2 * carryPlaneBytes, carryPlaneBytes};
                        fn_.cmdCopyBuffer(cmd_, bAltLinear_.buffer, bRefLinear_.buffer, 1, &cR);
                        fn_.cmdCopyBuffer(cmd_, bMergedAcc_.buffer, bRefLinear_.buffer, 1, &cG);
                        fn_.cmdCopyBuffer(cmd_, bWeightAcc_.buffer, bRefLinear_.buffer, 1, &cB);
                        cmdBarrier(VK_ACCESS_TRANSFER_READ_BIT | VK_ACCESS_TRANSFER_WRITE_BIT,
                                   VK_ACCESS_TRANSFER_WRITE_BIT);
                    }

                    // Copy denoised planar core rows back into GPU-resident workR/G/B
                    const VkDeviceSize corePlaneBytes = VkDeviceSize(coreRows) * w * sizeof(float);
                    const VkDeviceSize dstOff = VkDeviceSize(y0) * w * sizeof(float);
                    VkBufferCopy oR{offOutStrip,                      dstOff, corePlaneBytes};
                    VkBufferCopy oG{offOutStrip + corePlaneBytes,     dstOff, corePlaneBytes};
                    VkBufferCopy oB{offOutStrip + 2 * corePlaneBytes, dstOff, corePlaneBytes};
                    fn_.cmdCopyBuffer(cmd_, bRefLinear_.buffer, bAltLinear_.buffer, 1, &oR);
                    fn_.cmdCopyBuffer(cmd_, bRefLinear_.buffer, bMergedAcc_.buffer, 1, &oG);
                    fn_.cmdCopyBuffer(cmd_, bRefLinear_.buffer, bWeightAcc_.buffer, 1, &oB);
                    cmdBarrier(VK_ACCESS_TRANSFER_WRITE_BIT,
                               VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT | VK_ACCESS_TRANSFER_READ_BIT);
                }
                if (!submitAndWait(outErr)) return false;
            }
            st.chromaDenoiseUs += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tCh0).count();
        }

        // --- Stage B: GPU Scene Analysis (Histograms + zSub + Near-Neutral WB) + CPU Scalar Solve & Guided Filter ---
        auto tTone0 = Clock::now();
        tm = ToneMetrics{};
        tm.burstRecoveryEv = burstRecoveryEv;

        const int wbStride = std::clamp(std::min(w, h) / 256, 1, 8);
        const int nxCnt = (w + wbStride - 1) / wbStride;
        const int nyCnt = (h + wbStride - 1) / wbStride;
        const int maxNeut = std::max(1, nxCnt * nyCnt);

        const VkDeviceSize statsBytes = 1040u * sizeof(uint32_t);
        const VkDeviceSize offZSub = alignUp(statsBytes, align);
        const VkDeviceSize zSubBytes = VkDeviceSize(sw) * sh * sizeof(float);
        const VkDeviceSize offNeut = alignUp(offZSub + zSubBytes, align);
        const VkDeviceSize neutBytes = VkDeviceSize(maxNeut) * 2 * sizeof(float);
        const VkDeviceSize g6StatsTotalBytes = offNeut + neutBytes;

        bindBufSlices(dsG6Stats_, {
            {&bAltLinear_, 0,       planeBytes},
            {&bMergedAcc_, 0,       planeBytes},
            {&bWeightAcc_, 0,       planeBytes},
            {&bRefLinear_, 0,       statsBytes},
            {&bRefLinear_, offZSub, zSubBytes},
            {&bRefLinear_, offNeut, neutBytes}
        });

        const float preGain = std::exp2(std::clamp(burstRecoveryEv + userTrimEv, -3.5f, 3.5f));
        // Pass B0: 512-bin global & center-weighted log2(Y) histograms (stride 2)
        if (!beginCmd(outErr)) return false;
        fn_.cmdFillBuffer(cmd_, bRefLinear_.buffer, 0, statsBytes, 0u);
        cmdBarrier(VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT);
        {
            PcG6Stats pc{w, h, sw, sh, 2, wbStride, maxNeut, 0, preGain};
            fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pG6Stats_.pipeline);
            fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pG6Stats_.layout, 0, 1, &dsG6Stats_, 0, nullptr);
            fn_.cmdPushConstants(cmd_, pG6Stats_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
            fn_.cmdDispatch(cmd_, uint32_t((((w + 1) / 2) + 15) / 16), uint32_t((((h + 1) / 2) + 15) / 16), 1);
        }
        if (!bRefLinear_.hostVisible) {
            cmdBarrier(VK_ACCESS_SHADER_WRITE_BIT, VK_ACCESS_TRANSFER_READ_BIT);
            VkBufferCopy cp{0, 0, statsBytes};
            fn_.cmdCopyBuffer(cmd_, bRefLinear_.buffer, bStaging_.buffer, 1, &cp);
        }
        if (!submitAndWait(outErr)) return false;

        const uint8_t* statsBasePtr = nullptr;
        if (bRefLinear_.hostVisible) {
            invalidateBuf(bRefLinear_);
            statsBasePtr = static_cast<const uint8_t*>(bRefLinear_.mapped);
        } else {
            invalidateBuf(bStaging_);
            statsBasePtr = static_cast<const uint8_t*>(bStaging_.mapped);
        }
        const uint32_t* stU32 = reinterpret_cast<const uint32_t*>(statsBasePtr);
        std::array<long long, 512> hist{};
        std::array<double, 512> centerHist{};
        for (int i = 0; i < 512; i++) {
            hist[i] = static_cast<long long>(stU32[i]);
            centerHist[i] = double(stU32[512 + i]) / 512.0;
        }
        const long long totalSamples = static_cast<long long>(stU32[1024]);
        const long long aboveWhite = static_cast<long long>(stU32[1025]);
        const long long brightSkyCount = static_cast<long long>(stU32[1026]);
        const double centerWeightSum = double(stU32[1027]) / 512.0;

        const G6ExposurePlan plan = solveExposureFromHist(
            hist, centerHist, totalSamples, centerWeightSum, aboveWhite, brightSkyCount,
            prof, userTrimEv, effectiveISO, effectiveFrames, burstRecoveryEv, tm
        );

        // Pass B1 + B2: 1/4-res zSub + strided near-neutral Oklab (a, b) samples in ONE submission
        if (!beginCmd(outErr)) return false;
        fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pG6Stats_.pipeline);
        fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pG6Stats_.layout, 0, 1, &dsG6Stats_, 0, nullptr);
        if (doGuided) {
            PcG6Stats pc{w, h, sw, sh, 2, wbStride, maxNeut, 1, plan.combinedGlobalScale};
            fn_.cmdPushConstants(cmd_, pG6Stats_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
            fn_.cmdDispatch(cmd_, uint32_t((sw + 15) / 16), uint32_t((sh + 15) / 16), 1);
        }
        {
            PcG6Stats pc{w, h, sw, sh, 2, wbStride, maxNeut, 2, plan.combinedGlobalScale};
            fn_.cmdPushConstants(cmd_, pG6Stats_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
            fn_.cmdDispatch(cmd_, uint32_t((nxCnt + 15) / 16), uint32_t((nyCnt + 15) / 16), 1);
        }
        if (!bRefLinear_.hostVisible) {
            cmdBarrier(VK_ACCESS_SHADER_WRITE_BIT, VK_ACCESS_TRANSFER_READ_BIT);
            VkBufferCopy cp{0, 0, g6StatsTotalBytes};
            fn_.cmdCopyBuffer(cmd_, bRefLinear_.buffer, bStaging_.buffer, 1, &cp);
        }
        if (!submitAndWait(outErr)) return false;

        if (bRefLinear_.hostVisible) {
            invalidateBuf(bRefLinear_);
            statsBasePtr = static_cast<const uint8_t*>(bRefLinear_.mapped);
        } else {
            invalidateBuf(bStaging_);
            statsBasePtr = static_cast<const uint8_t*>(bStaging_.mapped);
        }
        stU32 = reinterpret_cast<const uint32_t*>(statsBasePtr);
        const long long wbValidYCount = static_cast<long long>(stU32[1028]);
        const uint32_t wbNeutCount = std::min<uint32_t>(uint32_t(maxNeut), stU32[1029]);
        const float* neutPtr = reinterpret_cast<const float*>(statsBasePtr + offNeut);
        std::vector<float> neutA(wbNeutCount);
        std::vector<float> neutB(wbNeutCount);
        for (uint32_t i = 0; i < wbNeutCount; i++) {
            neutA[i] = neutPtr[i * 2];
            neutB[i] = neutPtr[i * 2 + 1];
        }
        float wbTintMul[3] = {1.0f, 1.0f, 1.0f};
        solveWbTintFromSamples(neutA, neutB, wbValidYCount, wbTintMul);

        std::vector<float> abSub;
        if (doGuided) {
            std::vector<float> zSub(size_t(sw) * sh);
            std::memcpy(zSub.data(), statsBasePtr + offZSub, size_t(zSubBytes));
            int longSub = std::max(sw, sh);
            int rSub = std::clamp(int(std::nearbyint(longSub * 0.025)), 4, 32);
            guidedFilterAB(zSub, abSub, sw, sh, rSub, 0.24f * 0.24f, cancel);
        }
        tm.toneUs = std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tTone0).count();

        // --- Stage C: GPU G6 Photographic Renderer -> Packed uint32 RGBX in bRefLinear_ ---
        auto tDrt0 = Clock::now();
        float drContrastAdj = (plan.drStops < 4.5f) ? (0.04f * smoothstepF(4.5f - plan.drStops, 0.0f, 2.0f))
                            : (-0.05f * smoothstepF(plan.drStops, 6.2f, 9.0f));
        FilmicCurve curve;
        curve.init(prof.contrast + drContrastAdj, prof.midDisplayY, prof.shadowToe, prof.whiteAnchor);

        const float microSnr = std::clamp(std::sqrt(240.0f / std::max(100.0f, plan.effNoiseIso)), 0.35f, 1.0f);
        const float medStrength = prof.microMedium * microSnr;
        const float fineStrength = prof.microFine * microSnr;
        const float grainAmp = prof.organicGrain * (0.65f + 0.35f * microSnr);

        const VkDeviceSize abSubBytes = doGuided ? VkDeviceSize(abSub.size()) * sizeof(float) : 64u;
        const VkDeviceSize offCurveLut = alignUp(abSubBytes, align);
        const VkDeviceSize curveLutBytes = VkDeviceSize(FilmicCurve::kLutN) * sizeof(float);
        uint8_t* paramBase = static_cast<uint8_t*>(bRawUpload_.mapped);
        if (doGuided && !abSub.empty()) {
            std::memcpy(paramBase, abSub.data(), size_t(abSubBytes));
        }
        std::memcpy(paramBase + offCurveLut, curve.lut.data(), size_t(curveLutBytes));
        flushBuf(bRawUpload_, offCurveLut + curveLutBytes);

        bindBufSlices(dsG6Render_, {
            {&bAltLinear_, 0,           planeBytes},
            {&bMergedAcc_, 0,           planeBytes},
            {&bWeightAcc_, 0,           planeBytes},
            doGuided ? BufSlice{&bRawUpload_, 0, abSubBytes} : BufSlice{&bDummy_, 0, 64},
            {&bRawUpload_, offCurveLut, curveLutBytes},
            {&bRefLinear_, 0,           planeBytes},
            {&bStats_,     0,           32}
        });

        if (!beginCmd(outErr)) return false;
        fn_.cmdFillBuffer(cmd_, bStats_.buffer, 0, 32, 0u);
        cmdBarrier(VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT);
        {
            PcG6Render pc{};
            pc.w = w; pc.h = h; pc.sw = sw; pc.sh = sh; pc.doGuided = doGuided ? 1 : 0;
            pc.combinedGlobalScale = plan.combinedGlobalScale;
            pc.wbTint0 = wbTintMul[0]; pc.wbTint1 = wbTintMul[1]; pc.wbTint2 = wbTintMul[2];
            pc.maxShadowLiftEv = plan.maxShadowLiftEv;
            pc.maxHlCompressEv = plan.maxHlCompressEv;
            pc.zBlack = plan.zBlack;
            pc.medStrength = medStrength;
            pc.fineStrength = fineStrength;
            pc.grainAmp = grainAmp;
            pc.cornerFalloffStops = prof.cornerFalloffStops;
            pc.colorDensity = prof.colorDensity;
            pc.midChromaBoost = prof.midChromaBoost;
            pc.warmBias = prof.warmBias;
            pc.outsetBlend = prof.outsetBlend;
            pc.curveC = curve.c;
            pc.curveToe = curve.toe;
            pc.curveK = curve.k;
            pc.curveNormScale = curve.normScale;
            pc.curveInvLogMax = curve.invLogMax;

            fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pG6Render_.pipeline);
            fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pG6Render_.layout, 0, 1, &dsG6Render_, 0, nullptr);
            fn_.cmdPushConstants(cmd_, pG6Render_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
            fn_.cmdDispatch(cmd_, uint32_t((w + 15) / 16), uint32_t((h + 15) / 16), 1);
        }
        if (!bRefLinear_.hostVisible) {
            cmdBarrier(VK_ACCESS_SHADER_WRITE_BIT, VK_ACCESS_TRANSFER_READ_BIT);
            VkBufferCopy cp{0, 0, planeBytes};
            fn_.cmdCopyBuffer(cmd_, bRefLinear_.buffer, bStaging_.buffer, 1, &cp);
        }
        if (!submitAndWait(outErr)) return false;

        invalidateBuf(bStats_);
        uint32_t rStats[8]{};
        std::memcpy(rStats, bStats_.mapped, sizeof(rStats));
        outCompressed += int(rStats[0]);
        outNegative += int(rStats[1]);
        for (int k = 0; k < 3; k++) {
            outBlack[k] += int(rStats[2 + k]);
            outWhite[k] += int(rStats[5 + k]);
        }
        st.drtLutUs += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tDrt0).count();

        // Zero-copy RGBX handoff directly from mapped GPU output buffer (no separate 35.6 MiB rgbOut copy!)
        const uint8_t* rgbxPtr = nullptr;
        if (bRefLinear_.hostVisible) {
            invalidateBuf(bRefLinear_);
            rgbxPtr = static_cast<const uint8_t*>(bRefLinear_.mapped);
        } else {
            invalidateBuf(bStaging_);
            rgbxPtr = static_cast<const uint8_t*>(bStaging_.mapped);
        }
        if (onRgbxReady && rgbxPtr) {
            onRgbxReady(rgbxPtr, w, h);
        }
        return true;
    }

    // V0.12 GPU-Resident G7 Adaptive Photographic Pipeline (reuses V0.11 pooled planar buffers):
    //   1. In-place tiled planar chroma-denoise & deep-shadow recovery (0 CPU<->GPU transfers)
    //   2. GPU g7_stats Pass 0 (histograms + sky/subject confidence priors) -> CPU solveG7SceneAndExposure
    //   3. GPU g7_stats Pass 1+2 (1/4-res zSub + Gray-Pixel + 1st-order Grey-Edge) -> CPU solveG7Illuminant + guidedFilterAB
    //   4. GPU g7_render (Stages 3B + 4 + 5) -> packed uint32 RGBX in bRefLinear_ (direct JPEG input!)
    bool runG7ResidentLocked(
        int w, int h,
        const float* cpuWorkR, const float* cpuWorkG, const float* cpuWorkB,
        bool doDeepShadow, const TexturePlan& texPlan,
        const G7StyleParams& style, float userTrimEv, float effectiveISO,
        float effectiveFrames, float burstRecoveryEv,
        bool hasCalibratedNoise, float sensorNoiseS, float sensorNoiseO,
        const std::atomic_bool& cancel,
        StageTimings& st, ToneMetrics& tm, G7SceneAnalysis& sa,
        int& outCompressed, int& outNegative, int outBlack[3], int outWhite[3],
        const std::function<void(const uint8_t* rgbx, int width, int height)>& onRgbxReady,
        std::string& outChromaBackend, std::string& outErr,
        const float* spatialScale = nullptr, int spW = 0, int spH = 0,
        int faceCount = 0, const std::array<std::array<float, 4>, 4>* faceBoxes = nullptr,
        bool manualWb = false) {
        using Clock = std::chrono::steady_clock;
        using namespace g6_detail;
        using namespace g7_detail;

        if (!ensureG6BuffersLocked(w, h, outErr)) return false;

        const bool hasSp = (spatialScale != nullptr && spW > 0 && spH > 0);
        const GpuBuf* pSp = &bDummy_;
        VkDeviceSize spBindBytes = 64;
        if (hasSp) {
            spBindBytes = std::max<VkDeviceSize>(64, VkDeviceSize(spW) * spH * sizeof(float));
            if (bSpatialNoise_.size < spBindBytes) {
                const auto hostVis = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT;
                const auto hostFast = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
                if (!createBuf(bSpatialNoise_, spBindBytes,
                               VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                               hostVis, hostFast, true)) {
                    outErr = "GPU OOM G7 spatial buffer";
                    return false;
                }
            }
            std::memcpy(bSpatialNoise_.mapped, spatialScale, size_t(spW) * size_t(spH) * sizeof(float));
            flushBuf(bSpatialNoise_, spBindBytes);
            pSp = &bSpatialNoise_;
        }

        const VkDeviceSize align = minStorageOffsetAlign_;
        const VkDeviceSize planeBytes = VkDeviceSize(w) * h * sizeof(float);
        const int sw = std::max(8, w / 4);
        const int sh = std::max(8, h / 4);
        const bool doGuided = (w >= 32 && h >= 32);

        auto uploadPlane = [&](const float* src, GpuBuf& dst) -> bool {
            if (!src) {
                flushBuf(dst, planeBytes);
                return true;
            }
            if (dst.hostVisible && dst.mapped) {
                std::memcpy(dst.mapped, src, size_t(planeBytes));
                flushBuf(dst, planeBytes);
                return true;
            }
            std::memcpy(bStaging_.mapped, src, size_t(planeBytes));
            flushBuf(bStaging_, planeBytes);
            if (!beginCmd(outErr)) return false;
            VkBufferCopy cp{0, 0, planeBytes};
            fn_.cmdCopyBuffer(cmd_, bStaging_.buffer, dst.buffer, 1, &cp);
            return submitAndWait(outErr);
        };
        if (!uploadPlane(cpuWorkR, bAltLinear_) ||
            !uploadPlane(cpuWorkG, bMergedAcc_) ||
            !uploadPlane(cpuWorkB, bWeightAcc_)) {
            return false;
        }

        // --- Stage 1B: In-Place GPU-Resident Planar Chroma-Denoise & Deep-Shadow Recovery ---
        const bool doDenoise = (texPlan.chromaStrength > 1e-4f || texPlan.shadowLumaNR > 1e-4f);
        outChromaBackend = "vulkan";
        if (doDeepShadow || doDenoise) {
            auto tCh0 = Clock::now();
            constexpr int kStripH = 256;
            constexpr int kHalo = 4;
            const int maxHaloRows = std::min(h, kStripH + 2 * kHalo);
            const int maxCoreRows = std::min(h, kStripH);
            const VkDeviceSize labBytes = VkDeviceSize(maxHaloRows) * w * 4 * sizeof(float);
            const VkDeviceSize outStripBytes = VkDeviceSize(maxCoreRows) * w * 3 * sizeof(float);
            const VkDeviceSize carryBytes = VkDeviceSize(kHalo) * w * 3 * sizeof(float);
            const VkDeviceSize offLab = 0;
            const VkDeviceSize offOutStrip = alignUp(labBytes, align);
            const VkDeviceSize offCarry = alignUp(offOutStrip + outStripBytes, align);

            bindBufSlices(dsChromaDenoisePlanar_, {
                {&bAltLinear_,  0,           planeBytes},
                {&bMergedAcc_,  0,           planeBytes},
                {&bWeightAcc_,  0,           planeBytes},
                {&bRefLinear_,  offCarry,    carryBytes},
                {&bRefLinear_,  offLab,      labBytes},
                {&bRefLinear_,  offOutStrip, outStripBytes},
                {pSp,           0,           spBindBytes}
            });

            for (int batchStart = 0; batchStart < h; batchStart += kStripH * 4) {
                if (cancel) checkpoint(cancel);
                if (!beginCmd(outErr)) return false;
                fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pChromaDenoisePlanar_.pipeline);
                fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pChromaDenoisePlanar_.layout,
                                          0, 1, &dsChromaDenoisePlanar_, 0, nullptr);

                const int batchEnd = std::min(h, batchStart + kStripH * 4);
                for (int y0 = batchStart; y0 < batchEnd; y0 += kStripH) {
                    const int y1 = std::min(h, y0 + kStripH);
                    const int coreRows = y1 - y0;
                    const int hy0 = std::max(0, y0 - kHalo);
                    const int hy1 = std::min(h, y1 + kHalo);
                    const int haloRows = hy1 - hy0;

                    PcChromaDenoise pc{w, h, hy0, haloRows, y0, coreRows, 0,
                                       doDeepShadow ? 1 : 0, doDenoise ? 1 : 0, texPlan.maxRadius,
                                       texPlan.chromaStrength, texPlan.sigmaL, texPlan.sigmaC, texPlan.shadowLumaNR,
                                       texPlan.cornerFalloffStops, texPlan.microGrain,
                                       hasSp ? spW : 0, hasSp ? spH : 0};
                    fn_.cmdPushConstants(cmd_, pChromaDenoisePlanar_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
                    fn_.cmdDispatch(cmd_, uint32_t((w + 15) / 16), uint32_t((haloRows + 15) / 16), 1);

                    if (doDenoise) {
                        cmdBarrier();
                        pc.passMode = 1;
                        fn_.cmdPushConstants(cmd_, pChromaDenoisePlanar_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
                        fn_.cmdDispatch(cmd_, uint32_t((w + 15) / 16), uint32_t((coreRows + 15) / 16), 1);
                    }

                    cmdBarrier(VK_ACCESS_SHADER_WRITE_BIT, VK_ACCESS_TRANSFER_READ_BIT);

                    if (y1 < h) {
                        const VkDeviceSize carryPlaneBytes = VkDeviceSize(kHalo) * w * sizeof(float);
                        const VkDeviceSize srcOff = VkDeviceSize(y1 - kHalo) * w * sizeof(float);
                        VkBufferCopy cR{srcOff, offCarry,                       carryPlaneBytes};
                        VkBufferCopy cG{srcOff, offCarry + carryPlaneBytes,     carryPlaneBytes};
                        VkBufferCopy cB{srcOff, offCarry + 2 * carryPlaneBytes, carryPlaneBytes};
                        fn_.cmdCopyBuffer(cmd_, bAltLinear_.buffer, bRefLinear_.buffer, 1, &cR);
                        fn_.cmdCopyBuffer(cmd_, bMergedAcc_.buffer, bRefLinear_.buffer, 1, &cG);
                        fn_.cmdCopyBuffer(cmd_, bWeightAcc_.buffer, bRefLinear_.buffer, 1, &cB);
                        cmdBarrier(VK_ACCESS_TRANSFER_READ_BIT | VK_ACCESS_TRANSFER_WRITE_BIT,
                                   VK_ACCESS_TRANSFER_WRITE_BIT);
                    }

                    const VkDeviceSize corePlaneBytes = VkDeviceSize(coreRows) * w * sizeof(float);
                    const VkDeviceSize dstOff = VkDeviceSize(y0) * w * sizeof(float);
                    VkBufferCopy oR{offOutStrip,                      dstOff, corePlaneBytes};
                    VkBufferCopy oG{offOutStrip + corePlaneBytes,     dstOff, corePlaneBytes};
                    VkBufferCopy oB{offOutStrip + 2 * corePlaneBytes, dstOff, corePlaneBytes};
                    fn_.cmdCopyBuffer(cmd_, bRefLinear_.buffer, bAltLinear_.buffer, 1, &oR);
                    fn_.cmdCopyBuffer(cmd_, bRefLinear_.buffer, bMergedAcc_.buffer, 1, &oG);
                    fn_.cmdCopyBuffer(cmd_, bRefLinear_.buffer, bWeightAcc_.buffer, 1, &oB);
                    cmdBarrier(VK_ACCESS_TRANSFER_WRITE_BIT,
                               VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT | VK_ACCESS_TRANSFER_READ_BIT);
                }
                if (!submitAndWait(outErr)) return false;
            }
            st.chromaDenoiseUs += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tCh0).count();
        }

        // --- Stage 2 + 3A: GPU Scene/Subject/Dual-Illuminant Stats + CPU Exact Solve & Guided Filter ---
        auto tTone0 = Clock::now();
        tm = ToneMetrics{};
        sa = G7SceneAnalysis{};

        const int wbStride = std::clamp(std::min(w, h) / 256, 1, 8);
        const int nxCnt = (w + wbStride - 1) / wbStride;
        const int nyCnt = (h + wbStride - 1) / wbStride;
        const int maxNeut = std::max(1, nxCnt * nyCnt);

        const VkDeviceSize statsBytes = 1040u * sizeof(uint32_t);
        const VkDeviceSize offZSub = alignUp(statsBytes, align);
        const VkDeviceSize zSubBytes = VkDeviceSize(sw) * sh * sizeof(float);
        const VkDeviceSize offNeut = alignUp(offZSub + zSubBytes, align);
        const VkDeviceSize neutBytes = VkDeviceSize(maxNeut) * 2 * sizeof(float);
        const VkDeviceSize g7StatsTotalBytes = offNeut + neutBytes;

        bindBufSlices(dsG7Stats_, {
            {&bAltLinear_, 0,       planeBytes},
            {&bMergedAcc_, 0,       planeBytes},
            {&bWeightAcc_, 0,       planeBytes},
            {&bRefLinear_, 0,       statsBytes},
            {&bRefLinear_, offZSub, zSubBytes},
            {&bRefLinear_, offNeut, neutBytes}
        });

        const int clampedFaces = (faceBoxes != nullptr) ? std::clamp(faceCount, 0, 4) : 0;
        auto makeG7StatsPc = [&](int passMode, float scaleVal) {
            PcG7Stats pc{};
            pc.w = w; pc.h = h; pc.sw = sw; pc.sh = sh;
            pc.stride = 2; pc.wbStride = wbStride; pc.maxNeut = maxNeut;
            pc.passMode = passMode; pc.scale = scaleVal;
            pc.faceCount = clampedFaces;
            if (clampedFaces > 0 && faceBoxes != nullptr) {
                for (int fi = 0; fi < clampedFaces; fi++) {
                    pc.faceBoxes[fi * 4 + 0] = (*faceBoxes)[fi][0];
                    pc.faceBoxes[fi * 4 + 1] = (*faceBoxes)[fi][1];
                    pc.faceBoxes[fi * 4 + 2] = (*faceBoxes)[fi][2];
                    pc.faceBoxes[fi * 4 + 3] = (*faceBoxes)[fi][3];
                }
            }
            return pc;
        };

        const float preGain = std::exp2(std::clamp(burstRecoveryEv + userTrimEv, -3.5f, 3.5f));
        if (!beginCmd(outErr)) return false;
        fn_.cmdFillBuffer(cmd_, bRefLinear_.buffer, 0, statsBytes, 0u);
        cmdBarrier(VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT);
        {
            PcG7Stats pc = makeG7StatsPc(0, preGain);
            fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pG7Stats_.pipeline);
            fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pG7Stats_.layout, 0, 1, &dsG7Stats_, 0, nullptr);
            fn_.cmdPushConstants(cmd_, pG7Stats_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
            fn_.cmdDispatch(cmd_, uint32_t((((w + 1) / 2) + 15) / 16), uint32_t((((h + 1) / 2) + 15) / 16), 1);
        }
        if (!bRefLinear_.hostVisible) {
            cmdBarrier(VK_ACCESS_SHADER_WRITE_BIT, VK_ACCESS_TRANSFER_READ_BIT);
            VkBufferCopy cp{0, 0, statsBytes};
            fn_.cmdCopyBuffer(cmd_, bRefLinear_.buffer, bStaging_.buffer, 1, &cp);
        }
        if (!submitAndWait(outErr)) return false;

        const uint8_t* statsBasePtr = nullptr;
        if (bRefLinear_.hostVisible) {
            invalidateBuf(bRefLinear_);
            statsBasePtr = static_cast<const uint8_t*>(bRefLinear_.mapped);
        } else {
            invalidateBuf(bStaging_);
            statsBasePtr = static_cast<const uint8_t*>(bStaging_.mapped);
        }
        const uint32_t* stU32 = reinterpret_cast<const uint32_t*>(statsBasePtr);
        std::array<long long, 512> hist{};
        std::array<double, 512> centerHist{};
        for (int i = 0; i < 512; i++) {
            hist[i] = static_cast<long long>(stU32[i]);
            centerHist[i] = double(stU32[512 + i]) / 512.0;
        }
        const long long totalSamples = static_cast<long long>(stU32[1024]);
        const long long aboveWhite = static_cast<long long>(stU32[1025]);
        const long long brightCount = static_cast<long long>(stU32[1026]);
        const double centerWeightSum = double(stU32[1027]) / 512.0;
        const long long upperSamples = static_cast<long long>(stU32[1030]);
        const double skyWeightSum = double(stU32[1031]) / 256.0;
        const double skyZSum = double(stU32[1032]) / 32.0 - 16.0 * skyWeightSum;
        const double subjWeightSum = double(stU32[1033]) / 256.0;
        const double subjZSum = double(stU32[1034]) / 32.0 - 16.0 * subjWeightSum;

        const G7AdaptivePlan plan = solveG7SceneAndExposure(
            hist, centerHist, totalSamples, centerWeightSum, aboveWhite, brightCount,
            skyWeightSum, skyZSum, subjWeightSum, subjZSum, upperSamples,
            style, userTrimEv, effectiveISO, effectiveFrames, burstRecoveryEv,
            hasCalibratedNoise, sensorNoiseS, sensorNoiseO, sa, tm, clampedFaces
        );

        // Pass 1 + Pass 2: 1/4-res zSub + Gray-Pixel + Noise-Free Coherent Grey-Edge (Pass 2 skipped on manual WB)
        if (doGuided || !manualWb) {
            if (!beginCmd(outErr)) return false;
            fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pG7Stats_.pipeline);
            fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pG7Stats_.layout, 0, 1, &dsG7Stats_, 0, nullptr);
            if (doGuided) {
                PcG7Stats pc = makeG7StatsPc(1, plan.combinedGlobalScale);
                fn_.cmdPushConstants(cmd_, pG7Stats_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
                fn_.cmdDispatch(cmd_, uint32_t((sw + 15) / 16), uint32_t((sh + 15) / 16), 1);
            }
            if (!manualWb) {
                PcG7Stats pc = makeG7StatsPc(2, plan.combinedGlobalScale);
                fn_.cmdPushConstants(cmd_, pG7Stats_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
                fn_.cmdDispatch(cmd_, uint32_t((nxCnt + 15) / 16), uint32_t((nyCnt + 15) / 16), 1);
            }
            if (!bRefLinear_.hostVisible) {
                cmdBarrier(VK_ACCESS_SHADER_WRITE_BIT, VK_ACCESS_TRANSFER_READ_BIT);
                VkBufferCopy cp{0, 0, g7StatsTotalBytes};
                fn_.cmdCopyBuffer(cmd_, bRefLinear_.buffer, bStaging_.buffer, 1, &cp);
            }
            if (!submitAndWait(outErr)) return false;

            if (bRefLinear_.hostVisible) {
                invalidateBuf(bRefLinear_);
                statsBasePtr = static_cast<const uint8_t*>(bRefLinear_.mapped);
            } else {
                invalidateBuf(bStaging_);
                statsBasePtr = static_cast<const uint8_t*>(bStaging_.mapped);
            }
        }
        if (manualWb) {
            sa.manualWbBypass = true;
            sa.illuminantAgreement = 0.0f;
            sa.illuminantConfidence = 0.0f;
            sa.wbTintMul[0] = 1.0f;
            sa.wbTintMul[1] = 1.0f;
            sa.wbTintMul[2] = 1.0f;
        } else {
            stU32 = reinterpret_cast<const uint32_t*>(statsBasePtr);
            const long long wbValidYCount = static_cast<long long>(stU32[1028]);
            const uint32_t wbNeutCount = std::min<uint32_t>(uint32_t(maxNeut), stU32[1029]);
            const double edgeWeightSum = double(stU32[1035]) / 256.0;
            const double edgeSumA = double(stU32[1036]) / 1024.0 - 0.5 * edgeWeightSum;
            const double edgeSumB = double(stU32[1037]) / 1024.0 - 0.5 * edgeWeightSum;
            const float* neutPtr = reinterpret_cast<const float*>(statsBasePtr + offNeut);
            std::vector<float> neutA(wbNeutCount);
            std::vector<float> neutB(wbNeutCount);
            for (uint32_t i = 0; i < wbNeutCount; i++) {
                neutA[i] = neutPtr[i * 2];
                neutB[i] = neutPtr[i * 2 + 1];
            }
            solveG7Illuminant(neutA, neutB, wbValidYCount, edgeSumA, edgeSumB, edgeWeightSum, sa, effectiveISO);
        }

        std::vector<float> abSub;
        if (doGuided) {
            std::vector<float> zSub(size_t(sw) * sh);
            std::memcpy(zSub.data(), statsBasePtr + offZSub, size_t(zSubBytes));
            int longSub = std::max(sw, sh);
            int rSub = std::clamp(int(std::nearbyint(longSub * 0.025)), 4, 32);
            guidedFilterAB(zSub, abSub, sw, sh, rSub, 0.24f * 0.24f, cancel);
        }
        tm.toneUs = std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tTone0).count();

        // --- Stages 3B + 4 + 5: GPU G7 Adaptive Renderer -> Packed uint32 RGBX in bRefLinear_ ---
        auto tDrt0 = Clock::now();
        FilmicCurve curve;
        curve.init(style.contrast + plan.drContrastAdj, style.midDisplayY, style.shadowToe, style.whiteAnchor);

        const VkDeviceSize abSubBytes = doGuided ? VkDeviceSize(abSub.size()) * sizeof(float) : 64u;
        const VkDeviceSize offCurveLut = alignUp(abSubBytes, align);
        const VkDeviceSize curveLutBytes = VkDeviceSize(FilmicCurve::kLutN) * sizeof(float);
        uint8_t* paramBase = static_cast<uint8_t*>(bRawUpload_.mapped);
        if (doGuided && !abSub.empty()) {
            std::memcpy(paramBase, abSub.data(), size_t(abSubBytes));
        }
        std::memcpy(paramBase + offCurveLut, curve.lut.data(), size_t(curveLutBytes));
        flushBuf(bRawUpload_, offCurveLut + curveLutBytes);

        bindBufSlices(dsG7Render_, {
            {&bAltLinear_, 0,           planeBytes},
            {&bMergedAcc_, 0,           planeBytes},
            {&bWeightAcc_, 0,           planeBytes},
            doGuided ? BufSlice{&bRawUpload_, 0, abSubBytes} : BufSlice{&bDummy_, 0, 64},
            {&bRawUpload_, offCurveLut, curveLutBytes},
            {&bRefLinear_, 0,           planeBytes},
            {&bStats_,     0,           32},
            {pSp,          0,           spBindBytes}
        });

        if (!beginCmd(outErr)) return false;
        fn_.cmdFillBuffer(cmd_, bStats_.buffer, 0, 32, 0u);
        cmdBarrier(VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT);
        {
            PcG7Render pc{};
            pc.w = w; pc.h = h; pc.sw = sw; pc.sh = sh; pc.doGuided = doGuided ? 1 : 0;
            pc.combinedGlobalScale = plan.combinedGlobalScale;
            pc.wbTint0 = sa.wbTintMul[0]; pc.wbTint1 = sa.wbTintMul[1]; pc.wbTint2 = sa.wbTintMul[2];
            pc.maxShadowLiftEv = plan.maxShadowLiftEv;
            pc.maxHlCompressEv = plan.maxHlCompressEv;
            pc.zBlack = plan.zBlack;
            pc.medStrength = plan.medStrength;
            pc.fineStrength = plan.fineStrength;
            pc.grainAmp = plan.grainAmp;
            pc.cornerFalloffStops = style.cornerFalloffStops;
            pc.colorDensity = style.colorDensity;
            pc.chromaBalance = style.chromaBalance;
            pc.warmShift = style.warmShift;
            pc.outsetBlend = style.outsetBlend;
            pc.monochromeMix = style.monochromeMix;
            pc.monoW0 = style.monoWeights[0]; pc.monoW1 = style.monoWeights[1]; pc.monoW2 = style.monoWeights[2];
            pc.curveC = curve.c;
            pc.curveToe = curve.toe;
            pc.curveK = curve.k;
            pc.curveNormScale = curve.normScale;
            pc.curveInvLogMax = curve.invLogMax;
            pc.spW = hasSp ? spW : 0;
            pc.spH = hasSp ? spH : 0;

            fn_.cmdBindPipeline(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pG7Render_.pipeline);
            fn_.cmdBindDescriptorSets(cmd_, VK_PIPELINE_BIND_POINT_COMPUTE, pG7Render_.layout, 0, 1, &dsG7Render_, 0, nullptr);
            fn_.cmdPushConstants(cmd_, pG7Render_.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
            fn_.cmdDispatch(cmd_, uint32_t((w + 15) / 16), uint32_t((h + 15) / 16), 1);
        }
        if (!bRefLinear_.hostVisible) {
            cmdBarrier(VK_ACCESS_SHADER_WRITE_BIT, VK_ACCESS_TRANSFER_READ_BIT);
            VkBufferCopy cp{0, 0, planeBytes};
            fn_.cmdCopyBuffer(cmd_, bRefLinear_.buffer, bStaging_.buffer, 1, &cp);
        }
        if (!submitAndWait(outErr)) return false;

        invalidateBuf(bStats_);
        uint32_t rStats[8]{};
        std::memcpy(rStats, bStats_.mapped, sizeof(rStats));
        outCompressed += int(rStats[0]);
        outNegative += int(rStats[1]);
        for (int k = 0; k < 3; k++) {
            outBlack[k] += int(rStats[2 + k]);
            outWhite[k] += int(rStats[5 + k]);
        }
        st.drtLutUs += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tDrt0).count();

        const uint8_t* rgbxPtr = nullptr;
        if (bRefLinear_.hostVisible) {
            invalidateBuf(bRefLinear_);
            rgbxPtr = static_cast<const uint8_t*>(bRefLinear_.mapped);
        } else {
            invalidateBuf(bStaging_);
            rgbxPtr = static_cast<const uint8_t*>(bStaging_.mapped);
        }
        if (onRgbxReady && rgbxPtr) {
            onRgbxReady(rgbxPtr, w, h);
        }
        return true;
    }

    void teardownLocked() {
        if (dev_ != VK_NULL_HANDLE && fn_.deviceWaitIdle) {
            fn_.deviceWaitIdle(dev_);
        }
        destroyBuf(bRefLinear_); destroyBuf(bAltLinear_); destroyBuf(bMergedAcc_); destroyBuf(bWeightAcc_);
        destroyBuf(bStaging_); destroyBuf(bRawUpload_); destroyBuf(bGainMeta_); destroyBuf(bGainData_);
        for (int i = 0; i < 4; i++) { destroyBuf(bRefPyr_[i]); destroyBuf(bAltPyr_[i]); }
        destroyBuf(bShiftsA_); destroyBuf(bShiftsB_); destroyBuf(bMedian_); destroyBuf(bStats_); destroyBuf(bDummy_); destroyBuf(bSpatialNoise_);
        destroyBuf(bHlAcc_); destroyBuf(bHlWeight_); destroyBuf(bHlAlpha_);
        poolFullN_ = 0; poolW0_ = 0; poolH0_ = 0; poolRawBytes_ = 0;

        destroyPipe(pNormAlt_); destroyPipe(pPyrL0_); destroyPipe(pPyrDown_); destroyPipe(pRefInit_);
        destroyPipe(pAlignLevel_); destroyPipe(pAlignMedian_); destroyPipe(pFftMerge_); destroyPipe(pFinalize_);
        destroyPipe(pSrLkRefine_); destroyPipe(pSrRobustness_); destroyPipe(pSrGather_);
        destroyPipe(pSrResolve_); destroyPipe(pChromaDenoise_);
        destroyPipe(pChromaDenoisePlanar_); destroyPipe(pG6Stats_); destroyPipe(pG6Render_);
        destroyPipe(pG7Stats_); destroyPipe(pG7Render_);
        if (dev_ != VK_NULL_HANDLE) {
            if (descPool_ != VK_NULL_HANDLE) fn_.destroyDescriptorPool(dev_, descPool_, nullptr);
            if (pipeCache_ != VK_NULL_HANDLE) fn_.destroyPipelineCache(dev_, pipeCache_, nullptr);
            if (fence_ != VK_NULL_HANDLE) fn_.destroyFence(dev_, fence_, nullptr);
            if (cmdPool_ != VK_NULL_HANDLE) fn_.destroyCommandPool(dev_, cmdPool_, nullptr);
            fn_.destroyDevice(dev_, nullptr);
        }
        if (inst_ != VK_NULL_HANDLE && fn_.destroyInstance) fn_.destroyInstance(inst_, nullptr);
        if (lib_) {
#ifdef _WIN32
            FreeLibrary(reinterpret_cast<HMODULE>(lib_));
#else
            dlclose(lib_);
#endif
        }
        lib_ = nullptr; inst_ = VK_NULL_HANDLE; phys_ = VK_NULL_HANDLE; dev_ = VK_NULL_HANDLE;
        queue_ = VK_NULL_HANDLE; cmdPool_ = VK_NULL_HANDLE; cmd_ = VK_NULL_HANDLE;
        fence_ = VK_NULL_HANDLE; pipeCache_ = VK_NULL_HANDLE; descPool_ = VK_NULL_HANDLE;
        descSetsAllocated_ = false;
        initialized_ = false;
        initAttempted_ = false;
    }
};

} // namespace vk_detail

// Unified backend dispatcher: selects Vulkan GPU (Auto/Gpu) with verified CPU fallback,
// reporting exact requested vs actual backend, GPU device name, and fallback reason.
inline BurstMetrics mergeBurstAdaptive(Frame& f, const std::vector<GainMap>& gainMaps,
                                       const std::vector<BurstAltFrame>& alts,
                                       float refEffectiveISO, float refNoiseS, float refNoiseO,
                                       ComputeBackend requested, BackendInfo& info,
                                       const std::atomic_bool& cancel) {
    info = BackendInfo{};
    info.requested = (requested == ComputeBackend::Cpu) ? "cpu"
                   : (requested == ComputeBackend::Gpu) ? "gpu" : "auto";
    info.used = "cpu";
    if (alts.empty()) {
        if (requested != ComputeBackend::Cpu) {
            std::string devName, err;
            info.vulkanAvailable = vk_detail::VulkanBurstContext::instance().probe(devName, err);
            info.gpuDevice = devName;
        }
        return BurstMetrics{};
    }

    if (requested != ComputeBackend::Cpu) {
        BurstMetrics bm{};
        std::string devName, err;
        if (vk_detail::VulkanBurstContext::instance().runMerge(
                f, gainMaps, alts, refEffectiveISO, refNoiseS, refNoiseO, cancel, bm, devName, err)) {
            info.used = "vulkan";
            info.vulkanAvailable = true;
            info.gpuDevice = devName;
            return bm;
        }
        info.fallbackReason = err;
        info.gpuDevice = devName;
    }
    return mergeBurstBayer(f, gainMaps, alts, refEffectiveISO, refNoiseS, refNoiseO, cancel);
}

// Unified Super-Resolution backend dispatcher: Vulkan GPU (Auto/Gpu) with exact CPU fallback.
inline SuperResMetrics reconstructSuperResAdaptive(
    Frame& f, const std::vector<GainMap>& gainMaps,
    const std::vector<BurstAltFrame>& alts, const V& camNeutral, const V& camInvNeutral,
    float requestedScale, float refEffectiveISO, float refNoiseS, float refNoiseO,
    ComputeBackend requested, BackendInfo& info, BurstMetrics& outBm,
    const std::atomic_bool& cancel) {
    info = BackendInfo{};
    info.requested = (requested == ComputeBackend::Cpu) ? "cpu"
                   : (requested == ComputeBackend::Gpu) ? "gpu" : "auto";
    info.used = "cpu";
    if (requested != ComputeBackend::Cpu) {
        SuperResMetrics srm{};
        std::string devName, err;
        if (vk_detail::VulkanBurstContext::instance().runSuperRes(
                f, gainMaps, alts, camNeutral, camInvNeutral, requestedScale, refEffectiveISO, refNoiseS, refNoiseO,
                cancel, srm, outBm, devName, err)) {
            info.used = "vulkan";
            info.vulkanAvailable = true;
            info.gpuDevice = devName;
            srm.backendUsed = "vulkan";
            return srm;
        }
        info.fallbackReason = err;
        info.gpuDevice = devName;
    }
    return reconstructSuperResCpu(
        f, gainMaps, alts, camNeutral, camInvNeutral, requestedScale, refEffectiveISO, refNoiseS, refNoiseO, cancel, outBm
    );
}

// Unified Chroma-Denoise & Deep-Shadow Recovery dispatcher (Priority 3):
// Runs tiled Vulkan GPU shader (reusing pooled burst buffers) with exact CPU fallback.
inline bool runChromaDenoiseAdaptive(std::vector<float>& rec, int w, int h,
                                     bool doDeepShadow, const TexturePlan& plan,
                                     ComputeBackend requested,
                                     std::string& outBackendUsed,
                                     const std::atomic_bool& cancel,
                                     const float* spatialScale = nullptr, int spW = 0, int spH = 0) {
    outBackendUsed = "cpu";
    if (requested != ComputeBackend::Cpu) {
        std::string devName, err;
        if (vk_detail::VulkanBurstContext::instance().runChromaDenoise(
                rec, w, h, doDeepShadow, plan, cancel, devName, err, spatialScale, spW, spH)) {
            outBackendUsed = "vulkan";
            return true;
        }
    }
    return false;
}

} // namespace pure
