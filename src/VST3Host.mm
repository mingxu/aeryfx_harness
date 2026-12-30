#import "VST3Host.h"

#include "pluginterfaces/gui/iplugview.h"
#include "pluginterfaces/vst/ivstaudioprocessor.h"
#include "pluginterfaces/vst/ivsteditcontroller.h"
#include "public.sdk/source/common/memorystream.h"
#include "public.sdk/source/vst/hosting/hostclasses.h"
#include "public.sdk/source/vst/hosting/plugprovider.h"
#include "public.sdk/source/vst/hosting/parameterchanges.h"
#include "public.sdk/source/vst/hosting/processdata.h"
#include "pluginterfaces/vst/ivstprocesscontext.h"
#include "pluginterfaces/vst/vstspeaker.h"

#include <cmath>
#include <unordered_map>
#include <mutex>
#include <optional>

using namespace Steinberg;
using namespace Steinberg::Vst;
using VST3::Hosting::Module;

namespace
{
NSString* String(const std::string& value)
{
  return [[NSString alloc] initWithBytes:value.data() length:value.size() encoding:NSUTF8StringEncoding] ?: @"";
}

NSString* String(const String128& value)
{
  NSUInteger size = 0;
  while (size < 128 && value[size])
    ++size;
  return [[NSString alloc] initWithCharacters:reinterpret_cast<const unichar*>(value) length:size] ?: @"";
}

IPtr<HostApplication> HostContext()
{
  static const auto context = owned(new HostApplication);
  return context;
}

class ComponentHandler : public U::Implements<U::Directly<IComponentHandler>>
{
public:
  tresult PLUGIN_API beginEdit(ParamID) override { return kResultOk; }
  tresult PLUGIN_API endEdit(ParamID) override { return kResultOk; }
  tresult PLUGIN_API restartComponent(int32 flags) override
  {
    if (flags & kParamValuesChanged)
    {
      std::lock_guard lock(mMutex);
      mValues.clear();
      mPending.clear();
    }
    return flags & kReloadComponent ? kNotImplemented : kResultOk;
  }

  tresult PLUGIN_API performEdit(ParamID id, ParamValue value) override
  {
    if (!std::isfinite(value) || value < 0 || value > 1)
      return kInvalidArgument;
    std::lock_guard lock(mMutex);
    mValues[id] = value;
    mPending[id] = value;
    return kResultOk;
  }

  std::optional<ParamValue> value(ParamID id) const
  {
    std::lock_guard lock(mMutex);
    const auto entry = mValues.find(id);
    return entry == mValues.end() ? std::nullopt : std::optional<ParamValue>(entry->second);
  }

  void queue(ParameterChanges& changes)
  {
    std::lock_guard lock(mMutex);
    mQueued = mPending;
    for (const auto& [id, value] : mQueued)
    {
      int32 index = 0;
      if (auto* parameter = changes.addParameterData(id, index))
        parameter->addPoint(0, value, index);
    }
  }

  void commit()
  {
    std::lock_guard lock(mMutex);
    for (const auto& [id, value] : mQueued)
    {
      auto entry = mPending.find(id);
      if (entry != mPending.end() && entry->second == value)
        mPending.erase(entry);
    }
  }

  NSDictionary* pendingState() const
  {
    std::lock_guard lock(mMutex);
    NSMutableDictionary* state = [NSMutableDictionary dictionary];
    for (const auto& [id, value] : mPending)
      state[[@(id) stringValue]] = @(value);
    return state;
  }

private:
  mutable std::mutex mMutex;
  std::unordered_map<ParamID, ParamValue> mValues;
  std::unordered_map<ParamID, ParamValue> mPending;
  std::unordered_map<ParamID, ParamValue> mQueued;
};

class PlugFrame : public U::Implements<U::Directly<IPlugFrame>>
{
public:
  explicit PlugFrame(void (^callback)(NSSize)) : resized([callback copy]) {}

  tresult PLUGIN_API resizeView(IPlugView* view, ViewRect* rect) override
  {
    if (!view || !rect || rect->getWidth() <= 0 || rect->getHeight() <= 0)
      return kInvalidArgument;
    resized(NSMakeSize(rect->getWidth(), rect->getHeight()));
    return view->onSize(rect);
  }

private:
  void (^resized)(NSSize);
};

bool AudioEffect(const VST3::Hosting::ClassInfo& info)
{
  if (info.category() != kVstAudioEffectClass)
    return false;
  for (const auto& category : info.subCategories())
    if (category == "Instrument")
      return false;
  return true;
}
}

struct VST3Host::Impl
{
  Module::Ptr module;
  std::unique_ptr<PlugProvider> provider;
  IPtr<IEditController> controller;
  IPtr<IAudioProcessor> processor;
  HostProcessData data;
  ParameterChanges inputChanges;
  ProcessContext context{};
  int32 channels = 0, keyBus = -1, keyChannels = 0;
  bool active = false;
  bool processing = false;
  IPtr<ComponentHandler> handler;
  IPtr<IPlugView> editor;
  IPtr<PlugFrame> frame;
  bool attached = false;

  ~Impl()
  {
    if (editor)
    {
      if (attached)
        editor->removed();
      editor->setFrame(nullptr);
    }
    if (controller)
      controller->setComponentHandler(nullptr);
  }

  NSDictionary* parameter(const ParameterInfo& info) const
  {
    const double value = handler->value(info.id).value_or(controller->getParamNormalized(info.id));
    if (!std::isfinite(value))
      return nil;
    String128 display{};
    const bool formatted = controller->getParamStringByValue(info.id, value, display) == kResultOk;
    NSMutableDictionary* result = [@{
      @"id": @(info.id), @"name": String(info.title), @"units": String(info.units),
      @"minimum": @0, @"maximum": @1, @"default": @(info.defaultNormalizedValue), @"value": @(value),
      @"readable": @YES, @"writable": @(!(info.flags & ParameterInfo::kIsReadOnly)),
      @"flags": @(info.flags), @"step_count": @(info.stepCount)
    } mutableCopy];
    if (formatted)
      result[@"display"] = String(display);
    return result;
  }
};

std::vector<VST3Effect> InstalledVST3Effects()
{
  std::vector<VST3Effect> effects;
  for (const auto& path : Module::getModulePaths())
  {
    std::string error;
    const auto module = Module::create(path, error);
    if (!module)
      continue;
    const auto& factory = module->getFactory();
    for (const auto& info : factory.classInfos())
      if (AudioEffect(info))
        effects.push_back({String(path), String(info.ID().toString()), String(info.name()),
                           String(info.vendor().empty() ? factory.info().vendor() : info.vendor())});
  }
  return effects;
}

std::unique_ptr<VST3Host> VST3Host::Open(const VST3Effect& effect, NSString** error)
{
  auto impl = std::make_unique<Impl>();
  std::string loadError;
  impl->module = Module::create(effect.path.fileSystemRepresentation, loadError);
  if (!impl->module)
  {
    *error = String(loadError);
    return nullptr;
  }
  const auto& factory = impl->module->getFactory();
  const auto host = HostContext();
  factory.setHostContext(host);
  PluginContextFactory::instance().setPluginContext(host);
  for (const auto& info : factory.classInfos())
  {
    if (!AudioEffect(info) || (effect.classID.length && ![String(info.ID().toString()) isEqualToString:effect.classID]))
      continue;
    impl->provider = std::make_unique<PlugProvider>(factory, info);
    if (!impl->provider->initialize())
      break;
    impl->controller = impl->provider->getControllerPtr();
    impl->processor = U::cast<IAudioProcessor>(impl->provider->getComponentPtr());
    if (!impl->controller || !impl->processor)
      break;
    impl->handler = owned(new ComponentHandler);
    impl->controller->setComponentHandler(impl->handler);
    MemoryStream stream;
    if (impl->provider->getComponentPtr()->getState(&stream) == kResultOk)
    {
      stream.seek(0, IBStream::kIBSeekSet, nullptr);
      impl->controller->setComponentState(&stream);
    }
    return std::unique_ptr<VST3Host>(new VST3Host(std::move(impl)));
  }
  *error = @"Could not initialize the VST3 component and controller.";
  return nullptr;
}

VST3Host::VST3Host(std::unique_ptr<Impl> impl) : mImpl(std::move(impl))
{
}

VST3Host::~VST3Host() = default;

NSSize VST3Host::editorSize()
{
  if (!mImpl->editor)
    mImpl->editor = owned(mImpl->controller->createView(ViewType::kEditor));
  ViewRect rect{};
  if (!mImpl->editor || mImpl->editor->getSize(&rect) != kResultOk)
    return NSMakeSize(560, 360);
  return NSMakeSize(std::max(1, rect.getWidth()), std::max(1, rect.getHeight()));
}

bool VST3Host::attachEditor(NSView* container, void (^resized)(NSSize))
{
  auto& editor = mImpl->editor;
  if (!editor || editor->isPlatformTypeSupported(kPlatformTypeNSView) != kResultOk)
    return false;
  mImpl->frame = owned(new PlugFrame(resized));
  editor->setFrame(mImpl->frame);
  mImpl->attached = editor->attached((__bridge void*)container, kPlatformTypeNSView) == kResultOk;
  return mImpl->attached;
}

NSArray<NSDictionary*>* VST3Host::parameters() const
{
  NSMutableArray<NSDictionary*>* rows = [NSMutableArray array];
  for (int32 index = 0; index < mImpl->controller->getParameterCount(); ++index)
  {
    ParameterInfo info{};
    if (mImpl->controller->getParameterInfo(index, info) == kResultOk)
      if (NSDictionary* row = mImpl->parameter(info))
        [rows addObject:row];
  }
  return rows;
}

NSDictionary* VST3Host::parameter(uint32_t id) const
{
  for (int32 index = 0; index < mImpl->controller->getParameterCount(); ++index)
  {
    ParameterInfo info{};
    if (mImpl->controller->getParameterInfo(index, info) == kResultOk && info.id == id)
      return mImpl->parameter(info);
  }
  return nil;
}

NSDictionary* VST3Host::setParameter(uint32_t id, double value)
{
  NSDictionary* current = parameter(id);
  if (![current[@"writable"] boolValue] || !std::isfinite(value) || value < 0 || value > 1)
    return nil;
  const auto steps = [current[@"step_count"] intValue];
  if (steps > 0)
    value = std::round(value * steps) / steps;
  // The controller call updates the editor. The audio processor receives the edit separately.
  mImpl->controller->setParamNormalized(id, value);
  mImpl->handler->performEdit(id, value);
  return parameter(id);
}

NSDictionary* VST3Host::state() const
{
  MemoryStream component, controller;
  NSMutableDictionary* result = [NSMutableDictionary dictionary];
  if (mImpl->provider->getComponentPtr()->getState(&component) == kResultOk)
    result[@"component"] = [NSData dataWithBytes:component.getData() length:component.getSize()];
  if (mImpl->controller->getState(&controller) == kResultOk)
    result[@"controller"] = [NSData dataWithBytes:controller.getData() length:controller.getSize()];
  result[@"pending"] = mImpl->handler->pendingState();
  return result;
}

void VST3Host::restoreState(NSDictionary* state)
{
  if (![state isKindOfClass:NSDictionary.class])
    return;
  NSData* component = state[@"component"];
  NSData* controller = state[@"controller"];
  if ([component isKindOfClass:NSData.class] && component.length)
  {
    MemoryStream stream(const_cast<void*>(component.bytes), component.length);
    if (mImpl->provider->getComponentPtr()->setState(&stream) == kResultOk)
    {
      stream.seek(0, IBStream::kIBSeekSet, nullptr);
      mImpl->controller->setComponentState(&stream);
    }
  }
  if ([controller isKindOfClass:NSData.class] && controller.length)
  {
    MemoryStream stream(const_cast<void*>(controller.bytes), controller.length);
    mImpl->controller->setState(&stream);
  }
  NSDictionary* pending = state[@"pending"];
  if ([pending isKindOfClass:NSDictionary.class])
    for (NSString* key in pending)
    {
      NSNumber* value = pending[key];
      if ([key isKindOfClass:NSString.class] && [value isKindOfClass:NSNumber.class])
        setParameter(static_cast<uint32_t>(key.longLongValue), value.doubleValue);
    }
}

bool VST3Host::beginRender(double sampleRate, uint32_t channels, uint32_t blockFrames, uint32_t keyChannels)
{
  auto& host = *mImpl;
  auto component = host.provider->getComponentPtr();
  auto processor = host.processor;
  const auto numInputs = component->getBusCount(kAudio, kInput);
  const auto numOutputs = component->getBusCount(kAudio, kOutput);
  if (numInputs < 1 || numOutputs < 1 || channels < 1 || channels > 2 ||
      processor->canProcessSampleSize(kSample32) != kResultOk)
    return false;
  std::vector<SpeakerArrangement> inputs(numInputs), outputs(numOutputs);
  for (int32 i = 0; i < numInputs; ++i)
    processor->getBusArrangement(kInput, i, inputs[i]);
  for (int32 i = 0; i < numOutputs; ++i)
    processor->getBusArrangement(kOutput, i, outputs[i]);
  const auto main = channels == 1 ? SpeakerArr::kMono : SpeakerArr::kStereo;
  inputs[0] = outputs[0] = main;
  host.keyBus = -1;
  host.keyChannels = 0;
  if (keyChannels)
  {
    for (int32 i = 1; i < numInputs; ++i)
    {
      BusInfo aux{};
      if (component->getBusInfo(kAudio, kInput, i, aux) == kResultOk && aux.busType == kAux)
      {
        host.keyBus = i;
        break;
      }
    }
    if (host.keyBus < 0 || keyChannels > 2)
      return false;
    inputs[host.keyBus] = keyChannels == 1 ? SpeakerArr::kMono : SpeakerArr::kStereo;
  }
  processor->setBusArrangements(inputs.data(), numInputs, outputs.data(), numOutputs);
  BusInfo input{}, output{};
  if (component->getBusInfo(kAudio, kInput, 0, input) != kResultOk ||
      component->getBusInfo(kAudio, kOutput, 0, output) != kResultOk ||
      input.busType != kMain || output.busType != kMain ||
      input.channelCount != channels || output.channelCount != channels)
    return false;
  if (host.keyBus >= 0)
  {
    BusInfo aux{};
    if (component->getBusInfo(kAudio, kInput, host.keyBus, aux) != kResultOk ||
        (aux.channelCount != 1 && aux.channelCount != 2) ||
        component->activateBus(kAudio, kInput, host.keyBus, true) != kResultOk)
      return false;
    host.keyChannels = aux.channelCount;
  }
  for (int32 i = 0; i < numInputs; ++i)
    if (i != host.keyBus)
      component->activateBus(kAudio, kInput, i, i == 0);
  for (int32 i = 0; i < numOutputs; ++i)
    component->activateBus(kAudio, kOutput, i, i == 0);

  ProcessSetup setup{kOffline, kSample32, static_cast<int32>(blockFrames), sampleRate};
  if (processor->setupProcessing(setup) != kResultOk || component->setActive(true) != kResultOk)
    return false;
  host.active = true;
  const auto status = processor->setProcessing(true);
  if (status != kResultOk && status != kNotImplemented)
  {
    endRender();
    return false;
  }
  host.processing = true;
  host.channels = static_cast<int32>(channels);
  host.context = {};
  host.context.sampleRate = sampleRate;
  host.context.tempo = 120;
  host.context.state = ProcessContext::kPlaying | ProcessContext::kTempoValid |
                       ProcessContext::kContTimeValid;
  host.data.prepare(*component, 0, kSample32);
  host.data.processMode = kOffline;
  host.data.inputParameterChanges = &host.inputChanges;
  host.data.processContext = &host.context;
  return true;
}

void VST3Host::endRender()
{
  auto& host = *mImpl;
  if (host.processing)
  {
    host.processor->setProcessing(false);
    host.processing = false;
  }
  if (host.active)
  {
    host.provider->getComponentPtr()->setActive(false);
    host.active = false;
  }
  host.data.unprepare();
}

bool VST3Host::process(float* const* input, float* const* output, uint32_t frames, int64_t position,
                       float* const* key)
{
  auto& host = *mImpl;
  auto& data = host.data;
  for (int32 channel = 0; channel < host.channels; ++channel)
  {
    data.setChannelBuffer(kInput, 0, channel, input[channel]);
    data.setChannelBuffer(kOutput, 0, channel, output[channel]);
  }
  if (host.keyBus >= 0)
  {
    if (!key)
      return false;
    for (int32 channel = 0; channel < host.keyChannels; ++channel)
      data.setChannelBuffer(kInput, host.keyBus, channel, key[channel]);
    data.inputs[host.keyBus].silenceFlags = 0;
  }
  data.inputs[0].silenceFlags = data.outputs[0].silenceFlags = 0;
  data.numSamples = static_cast<int32>(frames);
  host.context.projectTimeSamples = host.context.continousTimeSamples = position;
  host.inputChanges.clearQueue();
  host.handler->queue(host.inputChanges);
  if (host.processor->process(data) != kResultOk)
    return false;
  for (int32 channel = 0; channel < host.channels; ++channel)
    if (data.outputs[0].silenceFlags & (1ULL << channel))
      std::fill_n(output[channel], frames, 0.0f);
  host.handler->commit();
  return true;
}

double VST3Host::tailSeconds(double sampleRate) const
{
  const auto samples = mImpl->processor->getTailSamples();
  return samples == kInfiniteTail ? 0 : static_cast<double>(samples) / sampleRate;
}
