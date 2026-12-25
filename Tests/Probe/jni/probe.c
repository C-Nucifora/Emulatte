#include <jni.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/system_properties.h>
#include <vulkan/vulkan.h>

struct property {
  JNIEnv *env;
  jstring value;
};

static void read_property(void *cookie, const char *name, const char *value, uint32_t serial) {
  (void)name;
  (void)serial;
  struct property *property = cookie;
  JNIEnv *env = property->env;
  property->value = (*env)->NewStringUTF(env, value);
}

JNIEXPORT jstring JNICALL Java_org_local_emulatte_probe_Vulkan_readProperty(
    JNIEnv *env, jclass clazz, jstring key) {
  (void)clazz;
  const char *name = (*env)->GetStringUTFChars(env, key, NULL);
  if (!name) return NULL;
  const prop_info *info = __system_property_find(name);
  (*env)->ReleaseStringUTFChars(env, key, name);
  struct property property = {.env = env};
  if (info) __system_property_read_callback(info, read_property, &property);
  return property.value;
}

static int success(JNIEnv *env, const char *call, VkResult result) {
  if (result == VK_SUCCESS) return 1;
  char message[128];
  snprintf(message, sizeof(message), "%s returned VkResult %d", call, result);
  jclass error = (*env)->FindClass(env, "java/lang/IllegalStateException");
  if (error) (*env)->ThrowNew(env, error, message);
  return 0;
}

static void queues(JNIEnv *env, jobject sink, jclass clazz, VkPhysicalDevice gpu) {
  jmethodID family = (*env)->GetMethodID(env, clazz, "queueFamily", "(II)V");
  if (!family) return;
  uint32_t count = 0;
  vkGetPhysicalDeviceQueueFamilyProperties(gpu, &count, NULL);
  if (!count) return;
  VkQueueFamilyProperties *families = calloc(count, sizeof(*families));
  if (!families) {
    success(env, "vkGetPhysicalDeviceQueueFamilyProperties", VK_ERROR_OUT_OF_HOST_MEMORY);
    return;
  }
  vkGetPhysicalDeviceQueueFamilyProperties(gpu, &count, families);
  for (uint32_t i = 0; i < count; i++) {
    (*env)->CallVoidMethod(env, sink, family, families[i].queueFlags, families[i].queueCount);
    if ((*env)->ExceptionCheck(env)) break;
  }
  free(families);
}

static void describe(JNIEnv *env, jobject sink, VkPhysicalDevice gpu, uint32_t instanceVersion) {
  jclass clazz = (*env)->GetObjectClass(env, sink);
  jmethodID device = (*env)->GetMethodID(env, clazz, "device", "([BIII)V");
  if (!device) return;
  jmethodID feature = (*env)->GetMethodID(env, clazz, "feature", "(Ljava/lang/String;Z)V");
  if (!feature) return;
  jmethodID extension = (*env)->GetMethodID(env, clazz, "extension", "(Ljava/lang/String;)V");
  if (!extension) return;

  VkPhysicalDeviceProperties properties;
  vkGetPhysicalDeviceProperties(gpu, &properties);
  // Vulkan names are UTF-8, while NewStringUTF expects modified UTF-8.
  jsize length = strlen(properties.deviceName);
  jbyteArray name = (*env)->NewByteArray(env, length);
  if (!name) return;
  (*env)->SetByteArrayRegion(env, name, 0, length, (const jbyte *)properties.deviceName);
  (*env)->CallVoidMethod(env, sink, device, name, properties.deviceType, properties.apiVersion,
                        properties.limits.maxPerStageDescriptorStorageBuffers);
  (*env)->DeleteLocalRef(env, name);
  if ((*env)->ExceptionCheck(env)) return;

  queues(env, sink, clazz, gpu);
  if ((*env)->ExceptionCheck(env)) return;

  VkPhysicalDeviceFeatures features;
  if (instanceVersion >= VK_API_VERSION_1_1 && properties.apiVersion >= VK_API_VERSION_1_1) {
    // Both features became core in 1.1. The extension list alone cannot tell us their values.
    VkPhysicalDeviceSamplerYcbcrConversionFeatures conversion = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SAMPLER_YCBCR_CONVERSION_FEATURES};
    VkPhysicalDeviceVariablePointersFeatures pointers = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VARIABLE_POINTERS_FEATURES, .pNext = &conversion};
    VkPhysicalDeviceFeatures2 extended = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, .pNext = &pointers};
    vkGetPhysicalDeviceFeatures2(gpu, &extended);
    features = extended.features;
    jmethodID extra = (*env)->GetMethodID(env, clazz, "extendedFeatures", "(ZZZ)V");
    if (!extra) return;
    (*env)->CallVoidMethod(env, sink, extra, pointers.variablePointersStorageBuffer == VK_TRUE,
                          pointers.variablePointers == VK_TRUE, conversion.samplerYcbcrConversion == VK_TRUE);
    if ((*env)->ExceptionCheck(env)) return;
  } else {
    vkGetPhysicalDeviceFeatures(gpu, &features);
  }
#define FEATURE(field) do { \
    jstring key = (*env)->NewStringUTF(env, #field); \
    if (!key) return; \
    (*env)->CallVoidMethod(env, sink, feature, key, features.field == VK_TRUE); \
    (*env)->DeleteLocalRef(env, key); \
    if ((*env)->ExceptionCheck(env)) return; \
  } while (0)
  FEATURE(robustBufferAccess);
  FEATURE(fullDrawIndexUint32);
  FEATURE(imageCubeArray);
  FEATURE(independentBlend);
  FEATURE(geometryShader);
  FEATURE(tessellationShader);
  FEATURE(sampleRateShading);
  FEATURE(dualSrcBlend);
  FEATURE(logicOp);
  FEATURE(multiDrawIndirect);
  FEATURE(drawIndirectFirstInstance);
  FEATURE(depthClamp);
  FEATURE(depthBiasClamp);
  FEATURE(fillModeNonSolid);
  FEATURE(depthBounds);
  FEATURE(wideLines);
  FEATURE(largePoints);
  FEATURE(alphaToOne);
  FEATURE(multiViewport);
  FEATURE(samplerAnisotropy);
  FEATURE(textureCompressionETC2);
  FEATURE(textureCompressionASTC_LDR);
  FEATURE(textureCompressionBC);
  FEATURE(occlusionQueryPrecise);
  FEATURE(pipelineStatisticsQuery);
  FEATURE(vertexPipelineStoresAndAtomics);
  FEATURE(fragmentStoresAndAtomics);
  FEATURE(shaderTessellationAndGeometryPointSize);
  FEATURE(shaderImageGatherExtended);
  FEATURE(shaderStorageImageExtendedFormats);
  FEATURE(shaderStorageImageMultisample);
  FEATURE(shaderStorageImageReadWithoutFormat);
  FEATURE(shaderStorageImageWriteWithoutFormat);
  FEATURE(shaderUniformBufferArrayDynamicIndexing);
  FEATURE(shaderSampledImageArrayDynamicIndexing);
  FEATURE(shaderStorageBufferArrayDynamicIndexing);
  FEATURE(shaderStorageImageArrayDynamicIndexing);
  FEATURE(shaderClipDistance);
  FEATURE(shaderCullDistance);
  FEATURE(shaderFloat64);
  FEATURE(shaderInt64);
  FEATURE(shaderInt16);
  FEATURE(shaderResourceResidency);
  FEATURE(shaderResourceMinLod);
  FEATURE(sparseBinding);
  FEATURE(sparseResidencyBuffer);
  FEATURE(sparseResidencyImage2D);
  FEATURE(sparseResidencyImage3D);
  FEATURE(sparseResidency2Samples);
  FEATURE(sparseResidency4Samples);
  FEATURE(sparseResidency8Samples);
  FEATURE(sparseResidency16Samples);
  FEATURE(sparseResidencyAliased);
  FEATURE(variableMultisampleRate);
  FEATURE(inheritedQueries);
#undef FEATURE

  uint32_t count = 0;
  const char *call = "vkEnumerateDeviceExtensionProperties";
  if (!success(env, call, vkEnumerateDeviceExtensionProperties(gpu, NULL, &count, NULL)) || !count) return;
  VkExtensionProperties *extensions = calloc(count, sizeof(*extensions));
  if (!extensions) {
    success(env, call, VK_ERROR_OUT_OF_HOST_MEMORY);
    return;
  }
  if (success(env, call, vkEnumerateDeviceExtensionProperties(gpu, NULL, &count, extensions))) {
    for (uint32_t i = 0; i < count; i++) {
      jstring key = (*env)->NewStringUTF(env, extensions[i].extensionName);
      if (!key) break;
      (*env)->CallVoidMethod(env, sink, extension, key);
      (*env)->DeleteLocalRef(env, key);
      if ((*env)->ExceptionCheck(env)) break;
    }
  }
  free(extensions);
}

JNIEXPORT void JNICALL Java_org_local_emulatte_probe_Vulkan_enumerate(JNIEnv *env, jobject sink) {
  uint32_t version = VK_API_VERSION_1_0;
  PFN_vkEnumerateInstanceVersion enumerate = (PFN_vkEnumerateInstanceVersion)
      vkGetInstanceProcAddr(NULL, "vkEnumerateInstanceVersion");
  if (enumerate && !success(env, "vkEnumerateInstanceVersion", enumerate(&version))) return;
  jclass clazz = (*env)->GetObjectClass(env, sink);
  jmethodID instance = (*env)->GetMethodID(env, clazz, "instance", "(I)V");
  if (!instance) return;
  (*env)->CallVoidMethod(env, sink, instance, version);
  if ((*env)->ExceptionCheck(env)) return;

  VkApplicationInfo app = {.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = version};
  VkInstanceCreateInfo info = {.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app};
  VkInstance handle;
  if (!success(env, "vkCreateInstance", vkCreateInstance(&info, NULL, &handle))) return;
  uint32_t count = 0;
  const char *call = "vkEnumeratePhysicalDevices";
  if (success(env, call, vkEnumeratePhysicalDevices(handle, &count, NULL)) && count) {
    VkPhysicalDevice *devices = calloc(count, sizeof(*devices));
    if (!devices) {
      success(env, call, VK_ERROR_OUT_OF_HOST_MEMORY);
    } else if (success(env, call, vkEnumeratePhysicalDevices(handle, &count, devices))) {
      for (uint32_t i = 0; i < count; i++) {
        describe(env, sink, devices[i], version);
        if ((*env)->ExceptionCheck(env)) break;
      }
    }
    free(devices);
  }
  vkDestroyInstance(handle, NULL);
}
