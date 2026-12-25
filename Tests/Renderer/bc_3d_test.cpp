// Compare stdout from bc_3d_test <renderer dir> on the same Mac with each build.
// The pinned Vulkan-Headers include the C++ bindings. Load only this renderer's Vulkan.
#define VK_NO_PROTOTYPES
#define VK_USE_PLATFORM_METAL_EXT
#define VULKAN_HPP_ENABLE_DYNAMIC_LOADER_TOOL 0
#include <vulkan/vulkan_raii.hpp>
#include <vulkan/vulkan_format_traits.hpp>

#import <Metal/MTLDevice.h>
#include <dlfcn.h>

#include <array>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

namespace {

using namespace vk;
using Physical = raii::PhysicalDevice;
constexpr auto kUsage = ImageUsageFlagBits::eSampled | ImageUsageFlagBits::eTransferSrc |
                        ImageUsageFlagBits::eTransferDst;
constexpr Extent3D kExtent{24, 16, 4};
constexpr auto kColor = ImageAspectFlagBits::eColor;

uint32_t memoryType(const Physical& gpu, MemoryRequirements req, MemoryPropertyFlags flags) {
    const auto props = gpu.getMemoryProperties();
    for (uint32_t i = 0; i < props.memoryTypeCount; ++i) {
        if ((req.memoryTypeBits & (1u << i)) &&
            (props.memoryTypes[i].propertyFlags & flags) == flags) {
            return i;
        }
    }
    throw std::runtime_error("no compatible memory type");
}

// The row and slice pitches are in texels. Each BC block covers 4 x 4 x 1 texels.
using Regions = std::array<BufferImageCopy, 2>;

void fill(std::vector<uint8_t>& data, const Regions& regions, uint32_t bytes) {
    uint32_t block = 0;
    for (const auto& r : regions) {
        for (uint32_t z = 0; z < r.imageExtent.depth; ++z) {
            for (uint32_t y = 0; y < r.imageExtent.height / 4; ++y) {
                const auto row = z * (r.bufferImageHeight / 4) + y;
                auto offset = r.bufferOffset + row * (r.bufferRowLength / 4) * bytes;
                for (uint32_t x = 0; x < r.imageExtent.width / 4; ++x) {
                    ++block;
                    for (uint32_t i = 0; i < bytes; ++i) {
                        data.at(offset++) = static_cast<uint8_t>(block + 17 * i);
                    }
                }
            }
        }
    }
}

void roundTrip(const Physical& gpu, const raii::Device& device, uint32_t family, Format format) {
    const auto bytes = blockSize(format);
    DeviceSize size = 256;
    auto region = [&](uint32_t mip, uint32_t row, uint32_t height) {
        const Extent3D extent{kExtent.width >> mip, kExtent.height >> mip, kExtent.depth >> mip};
        BufferImageCopy copy{size, row, height, {kColor, mip, 0, 1}, {}, extent};
        size += (row / 4) * (height / 4) * extent.depth * bytes;
        return copy;
    };
    // Different pitches in each direction expose matching stride mistakes.
    const Regions upload{region(0, 128, 20), region(1, 128, 12)};
    const Regions readback{region(0, 256, 24), region(1, 256, 16)};
    std::vector<uint8_t> expected(size, 0xcd);
    fill(expected, upload, bytes);

    raii::DeviceMemory imageMemory{nullptr}, bufferMemory{nullptr};
    raii::Image image(device, {{}, ImageType::e3D, format, kExtent, 2, 1,
                               SampleCountFlagBits::e1, ImageTiling::eOptimal, kUsage});
    const auto ir = image.getMemoryRequirements();
    imageMemory = device.allocateMemory({ir.size, memoryType(gpu, ir, {})});
    image.bindMemory(*imageMemory, 0);

    const auto usage = BufferUsageFlagBits::eTransferSrc | BufferUsageFlagBits::eTransferDst;
    raii::Buffer buffer(device, {{}, size, usage});
    const auto br = buffer.getMemoryRequirements();
    const auto host = MemoryPropertyFlagBits::eHostVisible | MemoryPropertyFlagBits::eHostCoherent;
    bufferMemory = device.allocateMemory({br.size, memoryType(gpu, br, host)});
    buffer.bindMemory(*bufferMemory, 0);
    void* mapped = bufferMemory.mapMemory(0, size);
    std::memcpy(mapped, expected.data(), size);
    fill(expected, readback, bytes);

    raii::CommandPool pool(device, {{}, family});
    auto commands = device.allocateCommandBuffers({*pool, CommandBufferLevel::ePrimary, 1});
    auto& cmd = commands.front();
    using Stage = PipelineStageFlagBits;
    using Access = AccessFlagBits;
    constexpr auto ignored = VK_QUEUE_FAMILY_IGNORED;
    constexpr auto dst = ImageLayout::eTransferDstOptimal;
    constexpr auto src = ImageLayout::eTransferSrcOptimal;
    const ImageSubresourceRange both{kColor, 0, 2, 0, 1};
    const ImageMemoryBarrier prepare{{}, Access::eTransferWrite, ImageLayout::eUndefined, dst,
                                     ignored, ignored, *image, both};
    const ImageMemoryBarrier copied{Access::eTransferWrite, Access::eTransferRead, dst, src,
                                    ignored, ignored, *image, both};
    const BufferMemoryBarrier ready{Access::eTransferWrite, Access::eHostRead,
                                    ignored, ignored, *buffer, 0, size};
    cmd.begin({});
    cmd.pipelineBarrier(Stage::eTopOfPipe, Stage::eTransfer, {}, {}, {}, prepare);
    cmd.copyBufferToImage(*buffer, *image, dst, upload);
    cmd.pipelineBarrier(Stage::eTransfer, Stage::eTransfer, {}, {}, {}, copied);
    cmd.copyImageToBuffer(*image, src, *buffer, readback);
    cmd.pipelineBarrier(Stage::eTransfer, Stage::eHost, {}, {}, ready, {});
    cmd.end();
    auto queue = device.getQueue(family, 0);
    queue.submit(SubmitInfo{}.setCommandBuffers(*cmd));
    queue.waitIdle();

    // Include the upload bytes and every padding byte in the comparison.
    const auto* actual = static_cast<const uint8_t*>(mapped);
    for (size_t i = 0; i < expected.size(); ++i) {
        if (actual[i] != expected[i]) {
            throw std::runtime_error(to_string(format) + " byte " + std::to_string(i) +
                                     " expected " + std::to_string(expected[i]) +
                                     " got " + std::to_string(actual[i]));
        }
    }
    bufferMemory.unmapMemory();
    std::cout << to_string(format) << " passed 24x16x4 and 12x8x2 with padding\n";
}

std::vector<Format> queryFormats(const Physical& gpu) {
    std::vector<Format> copies;
    constexpr auto required = FormatFeatureFlagBits::eSampledImage |
                              FormatFeatureFlagBits::eTransferSrc | FormatFeatureFlagBits::eTransferDst;
    // Core formats BC1 through BC7, ETC2 and EAC are consecutive, including sRGB variants.
    for (int id = VK_FORMAT_BC1_RGB_UNORM_BLOCK; id <= VK_FORMAT_EAC_R11G11_SNORM_BLOCK; ++id) {
        const auto format = static_cast<Format>(id);
        const auto f = gpu.getFormatProperties(format);
        std::cout << to_string(format) << " linear=" << uint32_t(f.linearTilingFeatures)
                  << " optimal=" << uint32_t(f.optimalTilingFeatures)
                  << " buffer=" << uint32_t(f.bufferFeatures) << '\n';
        for (auto type : {ImageType::e2D, ImageType::e3D}) {
            for (auto tiling : {ImageTiling::eOptimal, ImageTiling::eLinear}) {
                std::cout << "  " << to_string(type) << ' ' << to_string(tiling);
                ImageFormatProperties p;
                try {
                    p = gpu.getImageFormatProperties(format, type, tiling, kUsage);
                } catch (const FormatNotSupportedError&) {
                    std::cout << " unsupported\n";
                    continue;
                }
                std::cout << " max=" << p.maxExtent.width << 'x' << p.maxExtent.height << 'x'
                          << p.maxExtent.depth << " mips=" << p.maxMipLevels
                          << " layers=" << p.maxArrayLayers << " samples=" << uint32_t(p.sampleCounts)
                          << " bytes=" << p.maxResourceSize << '\n';
                if (id > VK_FORMAT_BC3_SRGB_BLOCK || type != ImageType::e3D ||
                    tiling != ImageTiling::eOptimal) continue;
                if ((f.optimalTilingFeatures & required) != required) {
                    throw std::runtime_error(to_string(format) + " missing sampled or transfer flags");
                }
                if (p.maxMipLevels >= 2 && p.maxArrayLayers >= 1 &&
                    p.maxExtent.width >= kExtent.width && p.maxExtent.height >= kExtent.height &&
                    p.maxExtent.depth >= kExtent.depth && (p.sampleCounts & SampleCountFlagBits::e1)) {
                    copies.push_back(format);
                }
            }
        }
    }
    return copies;
}

void test(const Physical& gpu) {
    const auto props = gpu.getProperties2<PhysicalDeviceProperties2, PhysicalDeviceDriverProperties>();
    const auto& p = props.get<PhysicalDeviceProperties2>().properties;
    if (props.get<PhysicalDeviceDriverProperties>().driverID != DriverId::eMoltenvk) {
        throw std::runtime_error("expected MoltenVK");
    }
    const auto features = gpu.getFeatures();
    const auto features2 = gpu.getFeatures2().features;
    std::cout << p.deviceName.data() << " vendor=" << p.vendorID << " device=" << p.deviceID
              << " api=" << p.apiVersion << " driver=" << p.driverVersion
              << " features.BC=" << features.textureCompressionBC
              << " features2.BC=" << features2.textureCompressionBC
              << " ETC2=" << features.textureCompressionETC2 << '\n';
    if (features.textureCompressionBC != features2.textureCompressionBC) {
        throw std::runtime_error("BC feature queries disagree");
    }
    const auto copies = queryFormats(gpu);
    const auto families = gpu.getQueueFamilyProperties();
    uint32_t family = 0;
    while (family < families.size() && !(families[family].queueFlags & QueueFlagBits::eGraphics)) {
        ++family;
    }
    if (family == families.size()) throw std::runtime_error("no graphics queue");

    const float priority = 1;
    const DeviceQueueCreateInfo queue{{}, family, 1, &priority};
    const char* extensions[] = {"VK_KHR_portability_subset", VK_EXT_METAL_OBJECTS_EXTENSION_NAME};
    for (bool enable : {false, true}) {
        PhysicalDeviceFeatures request;
        request.textureCompressionBC = enable;
        raii::Device device(gpu, {{}, 1, &queue, 0, nullptr, 2, extensions, &request});
        std::cout << "created device BC=" << enable << '\n';
        if (!enable) {
            // Check the same GPU even if MoltenVK has stopped advertising BC.
            ExportMetalDeviceInfoEXT metal;
            ExportMetalObjectsInfoEXT objects{&metal};
            device.exportMetalObjectsEXT(objects);
            if (!metal.mtlDevice) throw std::runtime_error("missing Metal device");
            const bool metalBC = metal.mtlDevice.supportsBCTextureCompression;
            if (metalBC != features.textureCompressionBC) {
                throw std::runtime_error("Metal and Vulkan disagree on BC support");
            }
            if (!metalBC) {
                std::cout << "BC unsupported by Metal, skipped enabled device and 3D copies\n";
                return;
            }
            if (copies.empty()) {
                throw std::runtime_error("BC supported but no 3D BC1, BC2 or BC3 copies to test");
            }
        } else {
            for (auto format : copies) roundTrip(gpu, device, family, format);
            std::cout << "3D copies passed=" << copies.size() << '\n';
        }
    }
}

}  // namespace

int main(int argc, char** argv) try {
    if (argc != 2) throw std::runtime_error("usage: bc_3d_test <renderer dir>");
    const auto dir = std::filesystem::canonical(argv[1]) / "lib64/vulkan";
    const auto icd = dir / "MoltenVK_icd.json";
    if (setenv("VK_DRIVER_FILES", icd.c_str(), 1) || setenv("VK_ICD_FILENAMES", icd.c_str(), 1)) {
        throw std::runtime_error("cannot set Vulkan driver path");
    }
    void* loader = dlopen((dir / "libvulkan.dylib").c_str(), RTLD_NOW | RTLD_LOCAL);
    if (!loader) throw std::runtime_error(dlerror());
    auto getProc = reinterpret_cast<PFN_vkGetInstanceProcAddr>(dlsym(loader, "vkGetInstanceProcAddr"));
    if (!getProc) throw std::runtime_error("missing vkGetInstanceProcAddr");
    const vk::raii::Context context(getProc);
    const vk::ApplicationInfo app{"bc_3d_test", 0, nullptr, 0, VK_API_VERSION_1_3};
    const char* ext = VK_KHR_PORTABILITY_ENUMERATION_EXTENSION_NAME;
    const vk::ExportMetalObjectCreateInfoEXT metal{vk::ExportMetalObjectTypeFlagBitsEXT::eMetalDevice};
    const vk::raii::Instance instance(context, {vk::InstanceCreateFlagBits::eEnumeratePortabilityKHR,
                                                &app, 0, nullptr, 1, &ext, &metal});
    const auto devices = instance.enumeratePhysicalDevices();
    if (devices.empty()) throw std::runtime_error("no physical devices");
    std::cout << "physical devices=" << devices.size() << '\n';
    for (const auto& gpu : devices) test(gpu);
    return 0;
} catch (const std::exception& error) {
    std::cerr << error.what() << '\n';
    return 1;
}
