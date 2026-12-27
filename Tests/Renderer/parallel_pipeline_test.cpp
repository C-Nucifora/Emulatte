// parallel_pipeline_test <renderer dir> on macOS. On Linux use VK_DRIVER_FILES
// to select a software driver and run without arguments.
#define VK_NO_PROTOTYPES
#define VULKAN_HPP_ENABLE_DYNAMIC_LOADER_TOOL 0
#include <vulkan/vulkan_raii.hpp>

#include <dlfcn.h>

#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <future>
#include <iostream>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

namespace {

using namespace vk;
constexpr auto kCompute = ShaderStageFlagBits::eCompute;
constexpr auto kStorage = DescriptorType::eStorageBuffer;

// A different literal changes MoltenVK's shader module key. Using n as an array
// length makes SPIRV-Cross emit a Metal macro for it. An add alone would use a
// function constant and miss the variant map in MVKShaderLibrary.
// glslangValidator -V -g0 test.comp, replacing the 0x12340000 literal with tag.
// #version 450
// layout(local_size_x = 1) in;
// layout(constant_id = 0) const uint n = 1;
// layout(std430, binding = 0) buffer Result { uint value; };
// void main() {
//     uint a[n];
//     a[0] = 0x12340000u;
//     value = a[0] + n;
// }
raii::ShaderModule shader(const raii::Device& device, uint32_t tag) {
    const uint32_t code[] = {
        0x07230203, 0x10000, 0x8000b, 27, 0, 0x20011, 1, 0x6000b, 1, 0x4c534c47,
        0x6474732e, 0x3035342e, 0, 0x3000e, 0, 1, 0x5000f, 5, 4, 0x6e69616d,
        0, 0x60010, 4, 17, 1, 1, 1, 0x40047, 7, 1,
        0, 0x30047, 16, 3, 0x50048, 16, 0, 0x23, 0, 0x40047,
        18, 0x21, 0, 0x40047, 18, 0x22, 0, 0x40047, 26, 11,
        25, 0x20013, 2, 0x30021, 3, 2, 0x40015, 6, 0x20, 0,
        0x40032, 6, 7, 1, 0x4001c, 8, 6, 7, 0x40020, 9,
        7, 8, 0x40015, 11, 0x20, 1, 0x4002b, 11, 12, 0,
        0x4002b, 6, 13, tag, 0x40020, 14, 7, 6, 0x3001e, 16,
        6, 0x40020, 17, 2, 16, 0x4003b, 17, 18, 2, 0x40020,
        22, 2, 6, 0x40017, 24, 6, 3, 0x4002b, 6, 25,
        1, 0x6002c, 24, 26, 25, 25, 25, 0x50036, 2, 4,
        0, 3, 0x200f8, 5, 0x4003b, 9, 10, 7, 0x50041, 14,
        15, 10, 12, 0x3003e, 15, 13, 0x50041, 14, 19, 10,
        12, 0x4003d, 6, 20, 19, 0x50080, 6, 21, 20, 7,
        0x50041, 22, 23, 18, 12, 0x3003e, 23, 21, 0x100fd, 0x10038,
    };
    return device.createShaderModule({{}, sizeof(code), code});
}

uint32_t hostMemory(const raii::PhysicalDevice& gpu, MemoryRequirements req) {
    const auto props = gpu.getMemoryProperties();
    const auto host = MemoryPropertyFlagBits::eHostVisible | MemoryPropertyFlagBits::eHostCoherent;
    for (uint32_t i = 0; i < props.memoryTypeCount; ++i) {
        if ((req.memoryTypeBits & (1u << i)) && (props.memoryTypes[i].propertyFlags & host) == host) {
            return i;
        }
    }
    throw std::runtime_error("no coherent host memory for storage buffer");
}

struct Variant {
    uint32_t module;
    uint32_t length;
};

uint32_t tag(uint32_t module) {
    return 100 * (module + 1);
}

void test(const raii::PhysicalDevice& gpu) {
    const auto props = gpu.getProperties2<PhysicalDeviceProperties2, PhysicalDeviceDriverProperties>();
    const bool molten = props.get<PhysicalDeviceDriverProperties>().driverID == DriverId::eMoltenvk;
#ifdef __APPLE__
    if (!molten) throw std::runtime_error("expected MoltenVK");
#endif
    std::cout << props.get<PhysicalDeviceProperties2>().properties.deviceName.data() << '\n';
    const auto families = gpu.getQueueFamilyProperties();
    uint32_t family = 0;
    while (family < families.size() && !(families[family].queueFlags & QueueFlagBits::eCompute)) {
        ++family;
    }
    if (family == families.size()) throw std::runtime_error("no compute queue");
    const float priority = 1;
    const DeviceQueueCreateInfo queueInfo{{}, family, 1, &priority};
    const char* subset = "VK_KHR_portability_subset";
    raii::Device device(gpu, {{}, 1, &queueInfo, 0, nullptr, molten ? 1u : 0u, &subset});
    auto queue = device.getQueue(family, 0);
    raii::CommandPool pool(device, {{}, family});

    raii::DeviceMemory memory{nullptr};
    raii::Buffer buffer(device, {{}, sizeof(uint32_t), BufferUsageFlagBits::eStorageBuffer});
    const auto req = buffer.getMemoryRequirements();
    memory = device.allocateMemory({req.size, hostMemory(gpu, req)});
    buffer.bindMemory(*memory, 0);
    void* mapped = memory.mapMemory(0, sizeof(uint32_t));
    const DescriptorSetLayoutBinding binding{0, kStorage, 1, kCompute};
    raii::DescriptorSetLayout setLayout(device, {{}, 1, &binding});
    raii::PipelineLayout layout(device, {{}, 1, &*setLayout});
    const DescriptorPoolSize size{kStorage, 1};
    const auto freeSets = DescriptorPoolCreateFlagBits::eFreeDescriptorSet;
    raii::DescriptorPool descriptors(device, {freeSets, 1, 1, &size});
    auto sets = device.allocateDescriptorSets({*descriptors, 1, &*setLayout});
    const DescriptorBufferInfo output{*buffer, 0, sizeof(uint32_t)};
    const WriteDescriptorSet write{*sets.front(), 0, 0, 1, kStorage, nullptr, &output};
    device.updateDescriptorSets(write, {});

    const std::vector<Variant> shared{{0, 2}, {0, 2}, {0, 3}, {0, 5}};
    const std::vector<Variant> additions{{1, 7}, {2, 11}, {3, 13}, {4, 17}};
    std::vector<raii::ShaderModule> modules;
    for (uint32_t i = 0; i <= additions.size(); ++i) modules.push_back(shader(device, tag(i)));

    auto create = [&](const raii::PipelineCache& cache, Variant v, bool reuse) {
        const SpecializationMapEntry entry{0, 0, sizeof(v.length)};
        const SpecializationInfo spec{1, &entry, sizeof(v.length), &v.length};
        const PipelineShaderStageCreateInfo stage{{}, kCompute, *modules.at(v.module), "main", &spec};
        PipelineCreationFeedback pipelineFeedback, shaderFeedback;
        const PipelineCreationFeedbackCreateInfo feedback{&pipelineFeedback, 1, &shaderFeedback};
        ComputePipelineCreateInfo info{{}, stage, *layout};
        info.pNext = &feedback;
        auto pipeline = device.createComputePipeline(cache, info);
        if (!*pipeline) throw std::runtime_error("no compute pipeline");
        // MoltenVK 1.4.0 reports shader library hits on the stage.
        using Flag = PipelineCreationFeedbackFlagBits;
        const auto hit = Flag::eValid | Flag::eApplicationPipelineCacheHit;
        if (molten && reuse && (shaderFeedback.flags & hit) != hit) {
            throw std::runtime_error("merged cache missed module " + std::to_string(v.module));
        }
        return pipeline;
    };

    auto check = [&](const raii::Pipeline& pipeline, Variant v, const std::string& phase) {
        std::memset(mapped, 0, sizeof(uint32_t));
        auto commands = device.allocateCommandBuffers({*pool, CommandBufferLevel::ePrimary, 1});
        auto& cmd = commands.front();
        cmd.begin({});
        cmd.bindPipeline(PipelineBindPoint::eCompute, *pipeline);
        cmd.bindDescriptorSets(PipelineBindPoint::eCompute, *layout, 0, *sets.front(), {});
        cmd.dispatch(1, 1, 1);
        const MemoryBarrier read{AccessFlagBits::eShaderWrite, AccessFlagBits::eHostRead};
        cmd.pipelineBarrier(PipelineStageFlagBits::eComputeShader, PipelineStageFlagBits::eHost,
                            {}, read, {}, {});
        cmd.end();
        queue.submit(SubmitInfo{}.setCommandBuffers(*cmd));
        queue.waitIdle();
        uint32_t actual;
        std::memcpy(&actual, mapped, sizeof(actual));
        const uint32_t expected = tag(v.module) + v.length;
        if (actual != expected) {
            throw std::runtime_error(phase + " module " + std::to_string(v.module) +
                                     " length " + std::to_string(v.length) +
                                     " expected " + std::to_string(expected) +
                                     " got " + std::to_string(actual));
        }
    };

    auto merged = device.createPipelineCache({});
    {
        // Default caches allow concurrent pipeline creation and merge source access.
        // Only this thread touches the merge destination, command pool and queue.
        auto source = device.createPipelineCache({});
        if (!*source || !*merged || *source == *merged) {
            throw std::runtime_error("expected two distinct pipeline caches");
        }
        std::vector<std::future<raii::Pipeline>> jobs;
        jobs.reserve(shared.size());
        std::promise<void> go;
        auto start = go.get_future().share();
        auto launch = [&](Variant v) {
            std::promise<void> ready;
            auto waiting = ready.get_future();
            auto worker = [&, start, v, ready = std::move(ready)]() mutable {
                ready.set_value();
                start.get();
                return create(source, v, false);
            };
            auto job = std::async(std::launch::async, std::move(worker));
            waiting.get();
            return job;
        };
        for (auto v : shared) jobs.push_back(launch(v));
        go.set_value();
        for (size_t i = 0; i < jobs.size(); ++i) check(jobs[i].get(), shared[i], "shared");

        // Copy the completed variants while each new module enters the source.
        for (auto v : additions) {
            auto job = launch(v);
            merged.merge(*source);
            check(job.get(), v, "addition");
        }
        // Include any inserts that finished after the concurrent merges.
        merged.merge(*source);
    }
    for (const auto* batch : {&shared, &additions}) {
        for (auto v : *batch) check(create(merged, v, true), v, "after source destruction");
    }
    memory.unmapMemory();
    std::cout << "shared specialisations=" << shared.size() << " additions=" << additions.size()
              << " checked after source destruction=" << shared.size() + additions.size()
              << (molten ? " with shader cache hits\n" : "\n");
}

}  // namespace

int main(int argc, char** argv) try {
#ifdef __APPLE__
    if (argc != 2) throw std::runtime_error("usage: parallel_pipeline_test <renderer dir>");
    const auto dir = std::filesystem::canonical(argv[1]) / "lib64/vulkan";
    const auto icd = dir / "MoltenVK_icd.json";
    if (setenv("VK_DRIVER_FILES", icd.c_str(), 1) || setenv("VK_ICD_FILENAMES", icd.c_str(), 1)) {
        throw std::runtime_error("cannot set Vulkan driver path");
    }
    void* loader = dlopen((dir / "libvulkan.dylib").c_str(), RTLD_NOW | RTLD_LOCAL);
#else
    if (argc != 1) throw std::runtime_error(std::string("usage: ") + argv[0]);
    void* loader = dlopen("libvulkan.so.1", RTLD_NOW | RTLD_LOCAL);
#endif
    if (!loader) throw std::runtime_error(dlerror());
    auto getProc = reinterpret_cast<PFN_vkGetInstanceProcAddr>(dlsym(loader, "vkGetInstanceProcAddr"));
    if (!getProc) throw std::runtime_error("missing vkGetInstanceProcAddr");
    const vk::raii::Context context(getProc);
    const vk::ApplicationInfo app{"parallel_pipeline_test", 0, nullptr, 0, VK_API_VERSION_1_3};
    const char* ext = VK_KHR_PORTABILITY_ENUMERATION_EXTENSION_NAME;
    const vk::raii::Instance instance(context, {vk::InstanceCreateFlagBits::eEnumeratePortabilityKHR,
                                                &app, 0, nullptr, 1, &ext});
    const auto devices = instance.enumeratePhysicalDevices();
    if (devices.empty()) throw std::runtime_error("no physical devices");
    for (const auto& gpu : devices) test(gpu);
    return 0;
} catch (const std::exception& error) {
    std::cerr << error.what() << '\n';
    return 1;
}
