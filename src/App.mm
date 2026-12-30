#include "LocalComponent.h"
#import "OfflineRender.h"
#import "LiveAudio.h"
#import "MCPServer.h"
#import "EditorAutomation.h"
#import "EditorRecorder.h"
#if HARNESS_VST3
#import "VST3Host.h"
#endif

#import <AppKit/AppKit.h>
#import <AudioToolbox/AUCocoaUIView.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreAudioKit/AUGenericView.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <cstdio>
#include <map>
#include <vector>

namespace
{
struct Effect
{
  AudioComponent component;
  NSString* name;
#if HARNESS_VST3
  VST3Effect vst3{};
#endif
};

struct Editor
{
  NSView* view;
  id<AUCocoaUIBase> factory;
};

Editor MakeEditor(AudioUnit unit)
{
  UInt32 size = 0;
  if (AudioUnitGetPropertyInfo(unit, kAudioUnitProperty_CocoaUI, kAudioUnitScope_Global,
                               0, &size, nullptr) == noErr &&
      size >= sizeof(AudioUnitCocoaViewInfo) && size % sizeof(CFTypeRef) == 0)
  {
    std::vector<CFTypeRef> values(size / sizeof(CFTypeRef));
    if (AudioUnitGetProperty(unit, kAudioUnitProperty_CocoaUI, kAudioUnitScope_Global,
                             0, values.data(), &size) == noErr)
    {
      NSURL* location = CFBridgingRelease(values[0]);
      NSBundle* bundle = location ? [NSBundle bundleWithURL:location] : nil;
      Editor editor{};
      for (std::size_t i = 1; i < values.size(); ++i)
      {
        NSString* className = CFBridgingRelease(values[i]);
        if (editor.view || !className)
          continue;
        Class factoryClass = [bundle classNamed:className];
        id<AUCocoaUIBase> factory = [[factoryClass alloc] init];
        if ([(NSObject*)factory respondsToSelector:@selector(uiViewForAudioUnit:withSize:)])
        {
          NSView* view = [factory uiViewForAudioUnit:unit withSize:NSMakeSize(560, 360)];
          if (view)
            editor = {view, factory};
        }
      }
      if (editor.view)
        return editor;
    }
  }
  return {[[AUGenericView alloc] initWithAudioUnit:unit], nil};
}

std::vector<Effect> InstalledEffects()
{
  std::vector<Effect> effects;
  constexpr OSType types[] = {kAudioUnitType_Effect, kAudioUnitType_MusicEffect};
  for (const auto type : types)
  {
    std::map<std::pair<OSType, OSType>, std::pair<std::size_t, UInt32>> registered;
    AudioComponentDescription query{};
    query.componentType = type;
    for (AudioComponent component = nullptr; (component = AudioComponentFindNext(component, &query));)
    {
      AudioComponentDescription description{};
      if (AudioComponentGetDescription(component, &description) != noErr ||
          description.componentFlags & kAudioComponentFlag_IsV3AudioUnit)
        continue;
      CFStringRef name = nullptr;
      if (AudioComponentCopyName(component, &name) != noErr || !name)
        continue;
      const Effect effect{component, CFBridgingRelease(name)};
      UInt32 version = 0;
      AudioComponentGetVersion(component, &version);
      const auto key = std::pair{description.componentSubType, description.componentManufacturer};
      const auto [slot, inserted] = registered.try_emplace(key, effects.size(), version);
      if (inserted)
        effects.push_back(effect);
      else if (version > slot->second.second)
      {
        effects[slot->second.first] = effect;
        slot->second.second = version;
      }
    }
  }
#if HARNESS_VST3
  for (const auto& effect : InstalledVST3Effects())
    effects.push_back({nullptr, [NSString stringWithFormat:@"%@: %@ (VST3)", effect.vendor, effect.name], effect});
#endif
  std::stable_sort(effects.begin(),effects.end(),[](const Effect& a,const Effect& b) {
    return [a.name localizedStandardCompare:b.name] == NSOrderedAscending;
  });
  return effects;
}
NSString* FourCC(OSType code)
{
  char bytes[] = {char(code >> 24), char(code >> 16), char(code >> 8), char(code)};
  return [[NSString alloc] initWithBytes:bytes length:sizeof(bytes) encoding:NSMacOSRomanStringEncoding] ?: @"";
}

NSDictionary* EffectInfo(const Effect& effect)
{
#if HARNESS_VST3
  if (!effect.component)
    return @{@"id": [@"vst3:" stringByAppendingString:effect.vst3.classID],
             @"name": effect.name, @"type": @"vst3", @"manufacturer": effect.vst3.vendor,
             @"subtype": effect.vst3.classID, @"path": effect.vst3.path};
#endif
  AudioComponentDescription description{};
  AudioComponentGetDescription(effect.component, &description);
  NSString* type = FourCC(description.componentType);
  NSString* subtype = FourCC(description.componentSubType);
  NSString* manufacturer = FourCC(description.componentManufacturer);
  return @{@"id": [NSString stringWithFormat:@"%@:%@:%@", type, subtype, manufacturer],
           @"name": effect.name, @"type": type, @"subtype": subtype, @"manufacturer": manufacturer};
}

NSString* ParameterName(const AudioUnitParameterInfo& info)
{
  NSString* name = info.cfNameString ? [(__bridge NSString*)info.cfNameString copy]
    : [[NSString alloc] initWithBytes:info.name length:strnlen(info.name, sizeof(info.name))
                            encoding:NSUTF8StringEncoding];
  if (info.cfNameString && (info.flags & kAudioUnitParameterFlag_CFNameRelease))
    CFRelease(info.cfNameString);
  return name ?: @"";
}

NSString* DisplayValue(AudioUnit unit, AudioUnitParameterID parameter, AudioUnitParameterValue value)
{
  AudioUnitParameterStringFromValue request{parameter, &value, nullptr};
  UInt32 size = sizeof(request);
  if (AudioUnitGetProperty(unit, kAudioUnitProperty_ParameterStringFromValue, kAudioUnitScope_Global,
                           0, &request, &size) == noErr && request.outString)
    return CFBridgingRelease(request.outString);
  return nil;
}

id JSONNumber(double value)
{
  return std::isfinite(value) ? (id)@(value) : NSNull.null;
}

NSDictionary* ParameterState(AudioUnit unit, AudioUnitParameterID parameter, const AudioUnitParameterInfo& info)
{
  AudioUnitParameterValue value = 0;
  NSMutableDictionary* result = [@{@"id": @(parameter), @"name": ParameterName(info),
    @"minimum": JSONNumber(info.minValue), @"maximum": JSONNumber(info.maxValue), @"default": JSONNumber(info.defaultValue),
    @"unit": @(info.unit), @"flags": @(info.flags), @"readable": @((info.flags & kAudioUnitParameterFlag_IsReadable) != 0),
    @"writable": @((info.flags & kAudioUnitParameterFlag_IsWritable) != 0)} mutableCopy];
  if (AudioUnitGetParameter(unit, parameter, kAudioUnitScope_Global, 0, &value) == noErr && std::isfinite(value))
  {
    result[@"value"] = @(value);
    if (info.flags & kAudioUnitParameterFlag_ValuesHaveStrings)
      result[@"display"] = DisplayValue(unit, parameter, value);
  }
  return result;
}

NSNumber* Number(id value)
{
  return [value isKindOfClass:NSNumber.class] &&
         CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID() &&
         std::isfinite([value doubleValue]) ? value : nil;
}

BOOL IsBoolean(id value)
{
  return value && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
}

void FindPresetControls(NSView* view, NSMutableArray<NSTextField*>* fields,
                        NSMutableArray<NSButton*>* buttons)
{
  if (view.hidden)
    return;
  if ([view isKindOfClass:NSTextField.class])
  {
    NSTextField* field = (NSTextField*)view;
    if (field.editable && field.enabled && [field.accessibilityLabel isEqualToString:@"Preset name"])
      [fields addObject:field];
  }
  if ([view isKindOfClass:NSButton.class])
  {
    NSButton* button = (NSButton*)view;
    if (button.enabled && [button.title isEqualToString:@"Save"])
      [buttons addObject:button];
  }
  for (NSView* child in view.subviews)
    FindPresetControls(child, fields, buttons);
}

NSURL* FileURL(id path)
{
  if (![path isKindOfClass:NSString.class])
    return nil;
  NSString* absolute = [path stringByExpandingTildeInPath];
  if (![absolute isAbsolutePath])
    return nil;
  NSURL* url = [NSURL fileURLWithPath:absolute].URLByResolvingSymlinksInPath;
  NSNumber* regular = nil;
  return [url getResourceValue:&regular forKey:NSURLIsRegularFileKey error:nil] && regular.boolValue ? url : nil;
}

NSDictionary* Tool(NSString* name, NSString* description, NSDictionary* properties, NSArray* required)
{
  return @{@"name": name, @"description": description, @"inputSchema": @{@"type": @"object",
    @"properties": properties, @"required": required, @"additionalProperties": @NO}};
}

NSArray<NSDictionary*>* Tools()
{
  NSDictionary* path = @{@"type": @"string", @"description": @"Absolute path to a local audio file; omitted uses the selected WAV."};
  NSDictionary* seconds = @{@"type": @"number", @"minimum": @0};
  NSDictionary* idValue = @{@"type": @"integer", @"minimum": @0, @"maximum": @4294967295};
  NSDictionary* boolean = @{@"type": @"boolean"};
  return [@[
    Tool(@"list_plugins", @"List installed effects and their format-specific IDs.", @{}, @[]),
    Tool(@"select_plugin", @"Open an effect in the desktop editor and use that same instance for subsequent calls.",
         @{@"id": @{@"type": @"string"}}, @[@"id"]),
    Tool(@"list_parameters", @"Discover the selected effect’s parameters, ranges, defaults and exposed values.", @{}, @[]),
    Tool(@"get_parameter", @"Read a global parameter by ID. Reports the exposed value, which may be the unmodulated base.",
         @{@"id": idValue}, @[@"id"]),
    Tool(@"set_parameter", @"Write a raw AU value or a normalized VST3 value and read it back.",
         @{@"id": idValue, @"value": @{@"type": @"number"}}, @[@"id", @"value"]),
    Tool(@"send_midi", @"Send a MIDI channel message to the selected Audio Unit during processed playback.",
         @{@"status": @{@"type": @"integer", @"minimum": @128, @"maximum": @239},
           @"data1": @{@"type": @"integer", @"minimum": @0, @"maximum": @127},
           @"data2": @{@"type": @"integer", @"minimum": @0, @"maximum": @127}},
         @[@"status", @"data1", @"data2"]),
    Tool(@"ui_show_editor", @"Restore the Harness editor window and bring it forward; reports whether a sheet is still open.", @{}, @[]),
    Tool(@"ui_preset_name", @"Enter a name in the visible plug-in preset form. Set submit to click its Save button.",
         @{@"name": @{@"type": @"string", @"minLength": @1, @"maxLength": @80}, @"submit": boolean}, @[@"name"]),
    Tool(@"convert_file", @"Render a mono or stereo WAV through the selected effect. Saves a unique WAV under ~/sounds and reports render stats.",
         @{@"path": path, @"tail_seconds": seconds,
           @"key_path": @{@"type": @[@"string", @"null"],
                           @"description": @"Separate offline key WAV. Use null to disconnect the key."},
           @"block_frames": @{@"type": @"integer", @"minimum": @1, @"maximum": @4096}}, @[]),
    Tool(@"play_file", @"Play a local file once or repeat a section. Set through_effect to audition the current AU live.",
         @{@"path": path, @"through_effect": boolean, @"loop": boolean, @"start_seconds": seconds, @"end_seconds": seconds}, @[]),
    Tool(@"stop_playback", @"Stop file playback or a file loop.", @{}, @[]),
    Tool(@"start_realtime", @"Send the Mac's default audio input through the selected effect to the default audio output.", @{}, @[]),
    Tool(@"stop_realtime", @"Stop monitoring the default audio input.", @{}, @[]),
    Tool(@"status", @"Read the selected effect, file paths, transport, and UI automation state.", @{}, @[])
  ] arrayByAddingObjectsFromArray:[EditorAutomationTools() arrayByAddingObjectsFromArray:EditorRecordingTools()]];
}

}

@interface HarnessApp : NSObject <NSApplicationDelegate, NSWindowDelegate, AVAudioPlayerDelegate>
@end

@implementation HarnessApp
{
  NSWindow* _window;
  NSPopUpButton* _plugins;
  NSPopUpButton* _appearance;
  NSButton* _rescan;
  NSButton* _choose;
  NSButton* _chooseKey;
  NSButton* _clearKey;
  NSButton* _render;
  NSButton* _dry;
  NSButton* _wet;
  NSButton* _stop;
  NSButton* _reveal;
  NSButton* _loop;
  NSButton* _monitor;
  NSTextField* _loopStart;
  NSTextField* _loopEnd;
  LiveAudio* _liveAudio;
  MCPServer* _mcp;
  NSButton* _mcpToggle;
  NSTextField* _mcpStatus;
  EditorAutomation* _automation;
  NSButton* _automationToggle;
  NSButton* _automationAccess;
  NSTextField* _automationStatus;
  EditorRecorder* _recorder;
  NSButton* _recordEditor;
  NSButton* _showRecording;
  NSTextField* _recordingStatus;
  NSString* _mode;
  AVAudioUnit* _effectNode;
  NSURL* _playingFile;
  NSDictionary* _playbackRange;
  BOOL _loading;
  BOOL _requestingInput;
  NSUInteger _inputRequest;
  NSTextField* _fileLabel;
  NSTextField* _keyLabel;
  NSTextField* _editorLabel;
  NSTextField* _status;
  NSScrollView* _editorScroll;
  NSView* _editorCover;
  std::vector<Effect> _effects;
  AudioUnit _unit;
#if HARNESS_VST3
  std::unique_ptr<VST3Host> _vst3;
#endif
  SInt64 _nextSampleTime;
  id<AUCocoaUIBase> _editorFactory;
  NSURL* _input;
  NSURL* _key;
  NSURL* _output;
  AVAudioPlayer* _player;
  BOOL _busy;
  NSInteger _appearanceChoice;
  NSString* _stateKey;
}

- (NSButton*)button:(NSString*)title action:(SEL)action
{
  return [NSButton buttonWithTitle:title target:self action:action];
}

- (void)applicationDidFinishLaunching:(NSNotification*)notification
{
  _appearanceChoice = 0;
  _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 760, 650)
                                      styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                        backing:NSBackingStoreBuffered defer:NO];
  // The delegate owns the window through effect teardown after the last window closes.
  _window.releasedWhenClosed = NO;
  _window.acceptsMouseMovedEvents = YES;
  _window.collectionBehavior |= NSWindowCollectionBehaviorFullScreenPrimary;
  _window.title = @"Audio Unit Harness";
  _window.delegate = self;
  _window.minSize = NSMakeSize(680, 470);
  [_window center];

  _plugins = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
  _plugins.target = self;
  _plugins.action = @selector(selectEffect:);
  [_plugins.widthAnchor constraintGreaterThanOrEqualToConstant:280].active = YES;
  _rescan = [self button:@"Rescan" action:@selector(rescan:)];
  _appearance = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
  [_appearance addItemsWithTitles:@[@"System", @"Light", @"Dark"]];
  _appearance.target = self;
  _appearance.action = @selector(chooseAppearance:);
  _appearance.accessibilityLabel = @"Appearance";
  _appearance.toolTip = @"Choose the appearance of the harness and plug-in editor.";
  _choose = [self button:@"Choose WAV…" action:@selector(chooseFile:)];
  _chooseKey = [self button:@"Choose key WAV…" action:@selector(chooseKeyFile:)];
  _clearKey = [self button:@"Clear key" action:@selector(clearKeyFile:)];
  _fileLabel = [NSTextField labelWithString:@"No WAV selected"];
  _fileLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
  [_fileLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
  _keyLabel = [NSTextField labelWithString:@"No offline key selected"];
  _keyLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
  [_keyLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];

  _editorLabel = [NSTextField labelWithString:@"Plugin controls"];
  _editorLabel.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
  _editorScroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 600, 330)];
  _editorScroll.borderType = NSBezelBorder;
  _editorScroll.hasVerticalScroller = YES;
  _editorScroll.hasHorizontalScroller = YES;
  _editorScroll.autohidesScrollers = YES;

  NSView* editorArea = [[NSView alloc] initWithFrame:NSZeroRect];
  _editorCover = [[NSView alloc] initWithFrame:NSZeroRect];
  _editorCover.hidden = YES;
  for (NSView* view in @[_editorScroll, _editorCover])
  {
    view.translatesAutoresizingMaskIntoConstraints = NO;
    [editorArea addSubview:view];
    [NSLayoutConstraint activateConstraints:@[
      [view.leadingAnchor constraintEqualToAnchor:editorArea.leadingAnchor],
      [view.trailingAnchor constraintEqualToAnchor:editorArea.trailingAnchor],
      [view.topAnchor constraintEqualToAnchor:editorArea.topAnchor],
      [view.bottomAnchor constraintEqualToAnchor:editorArea.bottomAnchor],
    ]];
  }

  _render = [self button:@"Render WAV" action:@selector(render:)];
  _dry = [self button:@"Play Dry" action:@selector(playDry:)];
  _wet = [self button:@"Play Processed" action:@selector(playWet:)];
  _stop = [self button:@"Stop" action:@selector(stopPlayback:)];
  _reveal = [self button:@"Show Output" action:@selector(reveal:)];
  _liveAudio = [[LiveAudio alloc] init];
  _loop = [self button:@"Loop Through Effect" action:@selector(loopFile:)];
  _monitor = [self button:@"Monitor Input" action:@selector(monitorInput:)];
  _loopStart = [NSTextField textFieldWithString:@"0"];
  _loopEnd = [NSTextField textFieldWithString:@""];
  _loopEnd.placeholderString = @"End of WAV";
  _loopStart.accessibilityLabel = @"Loop start in seconds";
  _loopEnd.accessibilityLabel = @"Loop end in seconds";
  [_loopStart.widthAnchor constraintEqualToConstant:65].active = YES;
  [_loopEnd.widthAnchor constraintEqualToConstant:85].active = YES;
  _status = [NSTextField wrappingLabelWithString:@""];
  _status.selectable = YES;

  NSStackView* pluginRow = [NSStackView stackViewWithViews:@[[NSTextField labelWithString:@"Audio effect"], _plugins, _rescan, _appearance]];
  NSStackView* fileRow = [NSStackView stackViewWithViews:@[_choose, _fileLabel]];
  NSStackView* keyRow = [NSStackView stackViewWithViews:@[_chooseKey, _clearKey, _keyLabel]];
  NSStackView* actionRow = [NSStackView stackViewWithViews:@[_render, _dry, _wet, _stop, _reveal]];
  NSStackView* loopRow = [NSStackView stackViewWithViews:@[
    [NSTextField labelWithString:@"Loop start (s)"], _loopStart,
    [NSTextField labelWithString:@"End (s)"], _loopEnd, _loop, _monitor]];
  _mcpToggle = [NSButton checkboxWithTitle:@"Enable MCP" target:self action:@selector(toggleMCP:)];
  _mcpToggle.toolTip = @"Allow local MCP clients to connect to this harness.";
  _mcpStatus = [NSTextField labelWithString:@""];
  _mcpStatus.selectable = YES;
  NSStackView* mcpRow = [NSStackView stackViewWithViews:@[_mcpToggle, _mcpStatus]];
  _automation = [[EditorAutomation alloc] init];
  _automationToggle = [NSButton checkboxWithTitle:@"Enable UI Automation" target:self
                                         action:@selector(toggleEditorAutomation:)];
  _automationAccess = [self button:@"Check or Grant Permissions" action:@selector(grantEditorPermissions:)];
  _automationStatus = [NSTextField labelWithString:@""];
  NSStackView* automationRow = [NSStackView stackViewWithViews:@[_automationToggle, _automationAccess, _automationStatus]];
  _recorder = [[EditorRecorder alloc] init];
  _recordEditor = [self button:@"Record Editor" action:@selector(toggleRecording:)];
  _showRecording = [self button:@"Show Recording" action:@selector(showRecording:)];
  _recordingStatus = [NSTextField labelWithString:@"Ready to record"];
  _recordingStatus.lineBreakMode = NSLineBreakByTruncatingMiddle;
  [_recordingStatus setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
  __weak HarnessApp* weakHarness = self;
  _recorder.onChange = ^{ [weakHarness updateActions]; };
  NSStackView* recordingRow = [NSStackView stackViewWithViews:@[_recordEditor, _showRecording, _recordingStatus]];
  NSStackView* layout = [NSStackView stackViewWithViews:@[pluginRow, fileRow, keyRow, _editorLabel, editorArea,
      actionRow, loopRow, mcpRow, automationRow, recordingRow, _status]];
  layout.orientation = NSUserInterfaceLayoutOrientationVertical;
  layout.alignment = NSLayoutAttributeLeading;
  layout.spacing = 12;
  layout.translatesAutoresizingMaskIntoConstraints = NO;
  NSView* content = _window.contentView;
  [content addSubview:layout];
  [NSLayoutConstraint activateConstraints:@[
    [layout.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:18],
    [layout.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-18],
    [layout.topAnchor constraintEqualToAnchor:content.topAnchor constant:18],
    [layout.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-18],
    [editorArea.widthAnchor constraintEqualToAnchor:layout.widthAnchor],
    [editorArea.heightAnchor constraintGreaterThanOrEqualToConstant:140],
    [fileRow.widthAnchor constraintEqualToAnchor:layout.widthAnchor],
    [_status.widthAnchor constraintEqualToAnchor:layout.widthAnchor],
  ]];
  [self setMCPEnabled:YES];
  [self refreshEditorAutomation];
  [_window makeKeyAndOrderFront:nil];
  [NSApp activateIgnoringOtherApps:YES];
  [self rescan:nil];
}

- (void)chooseAppearance:(id)sender
{
  _appearanceChoice = [sender isKindOfClass:NSPopUpButton.class] ? [sender indexOfSelectedItem] : [sender tag];
  NSAppearance* appearance = _appearanceChoice == 0 ? nil :
    [NSAppearance appearanceNamed:_appearanceChoice == 1 ? NSAppearanceNameAqua : NSAppearanceNameDarkAqua];
  NSApp.appearance = appearance;
  _window.appearance = appearance;
  _editorScroll.documentView.appearance = appearance;
  [_appearance selectItemAtIndex:_appearanceChoice];
  NSMenu* menu = [NSApp.mainMenu itemWithTitle:@"Appearance"].submenu;
  for (NSMenuItem* item in menu.itemArray)
    item.state = item.tag == _appearanceChoice ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)setMCPEnabled:(BOOL)enabled
{
  if (!enabled)
  {
    [_mcp stop];
    _mcp = nil;
    _mcpToggle.state = NSControlStateValueOff;
    _mcpStatus.stringValue = @"MCP off";
    return;
  }
  if (_mcp)
    return;

  __weak HarnessApp* weakSelf = self;
  NSError* serverError = nil;
  _mcp = [[MCPServer alloc] initWithTools:Tools() handler:^(NSString* name, NSDictionary* arguments, MCPReply reply) {
    HarnessApp* harness = weakSelf;
    if (harness)
      [harness runTool:name arguments:arguments reply:reply];
    else
      reply(nil, @"The harness is closing.");
  } error:&serverError];
  _mcpToggle.state = _mcp ? NSControlStateValueOn : NSControlStateValueOff;
  if (_mcp)
    _mcpStatus.stringValue = _mcp.endpoint;
  else if ([serverError.domain isEqualToString:NSPOSIXErrorDomain] && serverError.code == EADDRINUSE)
  {
    NSString* port = NSProcessInfo.processInfo.environment[@"AU_HARNESS_MCP_PORT"] ?: @"8765";
    _mcpStatus.stringValue = [NSString stringWithFormat:@"MCP off · Port %@ is in use", port];
  }
  else
    _mcpStatus.stringValue = [@"MCP off · " stringByAppendingString:serverError.localizedDescription ?: @"Could not start server"];
}

- (void)toggleMCP:(NSButton*)sender
{
  [self setMCPEnabled:sender.state == NSControlStateValueOn];
}

- (void)newHarnessInstance:(id)sender
{
  NSWorkspaceOpenConfiguration* config = [NSWorkspaceOpenConfiguration configuration];
  config.createsNewApplicationInstance = YES;
  [NSWorkspace.sharedWorkspace openApplicationAtURL:NSBundle.mainBundle.bundleURL configuration:config
                                 completionHandler:^(NSRunningApplication* app, NSError* error) {
    if (error)
      dispatch_async(dispatch_get_main_queue(), ^{
        self->_status.stringValue = [@"Could not open a new harness. " stringByAppendingString:error.localizedDescription];
      });
  }];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication*)sender { return YES; }

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication*)sender
{
  if (_busy || _loading)
    return NSTerminateCancel;
  if (_recorder.active)
  {
    if ([_recorder.status[@"state"] isEqual:@"recording"])
      [_recorder stopWithReply:^(NSDictionary* result, NSString* error) {
        [self->_mcp stop];
        [self closeEffect];
        [NSApp replyToApplicationShouldTerminate:YES];
      }];
    else return NSTerminateCancel;
    return NSTerminateLater;
  }
  [_mcp stop];
  [self closeEffect];
  return NSTerminateNow;
}

- (BOOL)windowShouldClose:(NSWindow*)sender
{
  if (_busy || _loading) return NO;
  if (_recorder.active)
  {
    if ([_recorder.status[@"state"] isEqual:@"recording"])
      [_recorder stopWithReply:^(NSDictionary* result, NSString* error) { [sender performClose:nil]; }];
    return NO;
  }
  return YES;
}

- (void)windowDidMove:(NSNotification*)notification { [_automation invalidate]; [_recorder editorGeometryChanged]; }
- (void)windowDidResize:(NSNotification*)notification { [_automation invalidate]; [_recorder editorGeometryChanged]; }
- (void)windowDidChangeScreen:(NSNotification*)notification { [_automation invalidate]; [_recorder editorGeometryChanged]; }

- (void)refreshEditorAutomation
{
  NSDictionary* status = _automation.status;
  _automationToggle.enabled = _mcp && [status[@"supported"] boolValue];
  _automationAccess.enabled = _automationToggle.enabled && _automation.enabled;
  if (![status[@"supported"] boolValue])
    _automationStatus.stringValue = @"Requires macOS 14+";
  else if (_automation.enabled)
    _automationStatus.stringValue = [NSString stringWithFormat:@"Screen: %@ · Input: %@",
      [status[@"screen_recording"] boolValue] ? @"allowed" : @"denied",
      [status[@"accessibility"] boolValue] ? @"allowed" : @"denied"];
  else
    _automationStatus.stringValue = @"Off";
}

- (void)applicationDidBecomeActive:(NSNotification*)notification { [self refreshEditorAutomation]; }

- (void)toggleEditorAutomation:(NSButton*)sender
{
  _automation.enabled = sender.state == NSControlStateValueOn;
  [self refreshEditorAutomation];
}

- (void)grantEditorPermissions:(id)sender
{
  if (_automation.enabled)
    [_automation requestPermissions];
  [self refreshEditorAutomation];
}

- (void)toggleRecording:(id)sender
{
  MCPReply report = ^(NSDictionary* result, NSString* error) {
    if (error) self->_status.stringValue = error;
    [self updateActions];
  };
  if (_recorder.active)
    [_recorder stopWithReply:report];
  else if (!CGPreflightScreenCaptureAccess())
  {
    CGRequestScreenCaptureAccess();
    _status.stringValue = @"Grant Screen Recording access, then click Record Editor again.";
  }
  else
    [_recorder startEditor:_editorScroll.documentView arguments:@{} reply:report];
}

- (void)showRecording:(id)sender
{
  id path = _recorder.status[@"path"];
  if ([path isKindOfClass:NSString.class])
    [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:path]]];
}

- (void)updateActions
{
  BOOL available = !_busy && !_loading;
  _plugins.enabled = available && !_recorder.active && !_effects.empty();
  _rescan.enabled = available && !_recorder.active;
  _choose.enabled = available;
  UInt32 inputBuses = 0, size = sizeof(inputBuses);
  _chooseKey.enabled = available && _unit &&
    AudioUnitGetProperty(_unit,kAudioUnitProperty_ElementCount,kAudioUnitScope_Input,0,&inputBuses,&size) == noErr &&
    inputBuses >= 2;
  _clearKey.enabled = available && _key != nil;
  BOOL canRender = _unit != nullptr;
#if HARNESS_VST3
  canRender = canRender || _vst3 != nullptr;
#endif
  _render.enabled = available && !_recorder.active && _input && canRender && !_liveAudio.running && !_requestingInput;
  _dry.enabled = available && _input;
  _wet.enabled = available && _output;
  _stop.enabled = _player.isPlaying || _liveAudio.running || _requestingInput;
  _loop.enabled = available && _input && _unit && !_requestingInput;
  _monitor.enabled = available && _unit && !_requestingInput;
  _monitor.title = [_mode isEqualToString:@"input"] ? @"Stop Monitoring" : @"Monitor Input";
  _reveal.enabled = !_busy && _output;
  _editorCover.hidden = !_busy;
  NSDictionary* recording = _recorder.status;
  NSString* state = recording[@"state"];
  _recordEditor.title = _recorder.active ? @"Stop Recording" : @"Record Editor";
  _recordEditor.enabled = [state isEqual:@"recording"] || (available && !_recorder.active && _editorScroll.documentView != nil);
  _showRecording.enabled = !_recorder.active && [recording[@"path"] isKindOfClass:NSString.class] &&
    [NSFileManager.defaultManager fileExistsAtPath:recording[@"path"]];
  if ([state isEqual:@"recording"]) _recordingStatus.stringValue = @"Recording editor + audio…";
  else if ([state isEqual:@"starting"]) _recordingStatus.stringValue = @"Starting recording…";
  else if ([state isEqual:@"stopping"]) _recordingStatus.stringValue = @"Finishing recording…";
  else if ([state isEqual:@"finished"]) _recordingStatus.stringValue = [recording[@"path"] lastPathComponent];
  else if ([state isEqual:@"failed"]) _recordingStatus.stringValue = recording[@"error"];
  else _recordingStatus.stringValue = @"Ready to record";
}

- (void)closeEffect
{
  [self saveEffectState];
  [_automation invalidate];
  [_window makeFirstResponder:nil];
#if HARNESS_VST3
  _vst3.reset();
#endif
  _editorScroll.documentView = nil;
  _editorScroll.hasVerticalScroller = YES;
  _editorFactory = nil;
  [self stopPlayback:nil];
  _effectNode = nil;
  _unit = nullptr;
  _stateKey = nil;
  _nextSampleTime = 0;
}

- (void)saveEffectState
{
#if HARNESS_VST3
  if (_vst3 && _stateKey)
  {
    [NSUserDefaults.standardUserDefaults setObject:_vst3->state() forKey:_stateKey];
    return;
  }
#endif
  if (!_unit || !_stateKey)
    return;
  CFPropertyListRef state = nullptr;
  UInt32 size = sizeof(state);
  if (AudioUnitGetProperty(_unit, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0, &state, &size) == noErr && state)
  {
    id value = CFBridgingRelease(state);
    [NSUserDefaults.standardUserDefaults setObject:value forKey:_stateKey];
  }
}

- (void)rescan:(id)sender
{
  [self closeEffect];
  _loading = YES;
  _status.stringValue = @"Scanning installed effects…";
  [self updateActions];
  _effects = InstalledEffects();
  _loading = NO;
  [_plugins removeAllItems];
  for (const auto& effect : _effects)
  {
    NSString* formatName = effect.component ? [effect.name stringByAppendingString:@" (AU)"] : effect.name;
    NSString* title = formatName;
    for (NSUInteger suffix = 2; [_plugins itemWithTitle:title]; ++suffix)
      title = [NSString stringWithFormat:@"%@ (%lu)", formatName, (unsigned long)suffix];
    [_plugins addItemWithTitle:title];
  }
  if (_effects.empty())
  {
    [_plugins addItemWithTitle:@"No effects found"];
    [self discardPreview];
    _editorLabel.stringValue = @"Plugin controls";
    _status.stringValue = @"Open the harness from a logged-in Mac desktop and check that auval -a lists Audio Units. Install an AUv2 or VST3 effect, then rescan.";
    [self updateActions];
    return;
  }
  NSInteger selection = 0;
  NSString* lastEffect = [NSUserDefaults.standardUserDefaults stringForKey:@"LastAudioUnit"];
  for (std::size_t i = 0; i < _effects.size(); ++i)
  {
    if ([EffectInfo(_effects[i])[@"id"] isEqualToString:lastEffect])
    {
      selection = static_cast<NSInteger>(i);
      break;
    }
  }
  [_plugins selectItemAtIndex:selection];
  [self selectEffect:nil];
}

- (void)selectEffect:(id)sender
{
  [self openEffectAtIndex:_plugins.indexOfSelectedItem reply:nil];
}

- (void)fitWindowToEditor:(NSSize)editorSize within:(NSRect)available
{
  if (!std::isfinite(editorSize.width) || !std::isfinite(editorSize.height) ||
      editorSize.width <= 0 || editorSize.height <= 0 || NSIsEmptyRect(available) ||
      (_window.styleMask & NSWindowStyleMaskFullScreen))
    return;

  [_window.contentView layoutSubtreeIfNeeded];
  const NSSize viewport = [NSScrollView frameSizeForContentSize:editorSize
                                        horizontalScrollerClass:nil verticalScrollerClass:nil
                                                     borderType:_editorScroll.borderType
                                                    controlSize:NSControlSizeRegular
                                                  scrollerStyle:_editorScroll.scrollerStyle];
  const NSRect current = _window.frame;
  const NSSize minimum = _window.minSize;
  const CGFloat width = std::ceil(current.size.width-_editorScroll.frame.size.width+viewport.width);
  const CGFloat height = std::ceil(current.size.height-_editorScroll.frame.size.height+std::max<CGFloat>(140,viewport.height));
  NSRect frame = NSMakeRect(current.origin.x,0,
                           std::min(std::max(width,minimum.width),available.size.width),
                           std::min(std::max(height,minimum.height),available.size.height));
  frame.origin.x = std::clamp(frame.origin.x,NSMinX(available),NSMaxX(available)-frame.size.width);
  frame.origin.y = std::clamp(NSMaxY(current)-frame.size.height,NSMinY(available),NSMaxY(available)-frame.size.height);
  [_window setFrame:frame display:YES];
}

- (void)showEditorHeader
{
  [_editorScroll.window.contentView layoutSubtreeIfNeeded];
  NSView* editor=_editorScroll.documentView;
  if(!editor)return;
  NSClipView* clip=_editorScroll.contentView;
  const NSRect frame=editor.frame;
  const NSRect viewport=clip.bounds;
  const CGFloat top=editor.isFlipped?NSMinY(frame):NSMaxY(frame)-NSHeight(viewport);
  [clip scrollToPoint:NSMakePoint(NSMinX(frame),top)];
  [_editorScroll reflectScrolledClipView:clip];
}

#if HARNESS_VST3
- (void)openVST3Effect:(const Effect&)effect info:(NSDictionary*)selected reply:(MCPReply)reply
{
  _loading = YES;
  _status.stringValue = [NSString stringWithFormat:@"Opening %@…", effect.name];
  [self updateActions];
  NSString* error = nil;
  _vst3 = VST3Host::Open(effect.vst3, &error);
  if (_vst3)
  {
    _stateKey = [@"VST3State." stringByAppendingString:selected[@"id"]];
    _vst3->restoreState([NSUserDefaults.standardUserDefaults dictionaryForKey:_stateKey]);
    const NSSize size = _vst3->editorSize();
    NSView* container = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, size.width, size.height)];
    _editorScroll.documentView = container;
    __weak HarnessApp* weakSelf = self;
    __weak NSView* weakContainer = container;
    const bool attached = _vst3->attachEditor(container, ^(NSSize editorSize) {
      HarnessApp* owner = weakSelf;
      NSView* editorContainer = weakContainer;
      if (!owner || !editorContainer)
        return;
      [editorContainer setFrameSize:editorSize];
      NSScreen* screen = owner->_window.screen ?: NSScreen.mainScreen;
      if (screen)
        [owner fitWindowToEditor:editorSize within:screen.visibleFrame];
      [owner->_automation invalidate];
    });
    [NSUserDefaults.standardUserDefaults setObject:selected[@"id"] forKey:@"LastAudioUnit"];
    if (attached)
    {
      _editorLabel.stringValue = @"VST3 plug-in editor";
      NSScreen* screen = _window.screen ?: NSScreen.mainScreen;
      if (screen)
        [self fitWindowToEditor:container.frame.size within:screen.visibleFrame];
      [self showEditorHeader];
      _status.stringValue = @"VST3 editor is ready.";
    }
    else
    {
      _editorScroll.documentView = nil;
      _editorLabel.stringValue = @"VST3 parameters";
      _status.stringValue = @"The VST3 component is open. It did not provide a macOS editor.";
    }
  }
  else
  {
    _editorLabel.stringValue = @"Plugin controls";
    _status.stringValue = error ?: @"Could not open the VST3 effect.";
  }
  _loading = NO;
  [self updateActions];
  if (reply)
    reply(_vst3 ? selected : nil, _vst3 ? nil : _status.stringValue);
}
#endif

- (void)openEffectAtIndex:(NSInteger)index reply:(MCPReply)reply
{
  if (_busy || _loading || _recorder.active || index < 0 || static_cast<std::size_t>(index) >= _effects.size())
  {
    if (reply)
      reply(nil, @"The effect is unavailable or the harness is busy.");
    return;
  }
  [_plugins selectItemAtIndex:index];
  [self discardPreview];
  [self closeEffect];
  const auto& effect = _effects[index];
  NSDictionary* selected = EffectInfo(effect);
#if HARNESS_VST3
  if (!effect.component)
  {
    [self openVST3Effect:effect info:selected reply:reply];
    return;
  }
#endif
  AudioComponentDescription description{};
  AudioComponentGetDescription(effect.component, &description);
  _loading = YES;
  _status.stringValue = [NSString stringWithFormat:@"Opening %@…", effect.name];
  [self updateActions];
  [AVAudioUnit instantiateWithComponentDescription:description options:kAudioComponentInstantiation_LoadInProcess
                                 completionHandler:^(AVAudioUnit* node, NSError* error) {
    dispatch_async(dispatch_get_main_queue(), ^{
      self->_loading = NO;
      self->_effectNode = node;
      self->_unit = node.audioUnit;
      if (self->_unit)
      {
        [NSUserDefaults.standardUserDefaults setObject:selected[@"id"] forKey:@"LastAudioUnit"];
        self->_stateKey = [@"AudioUnitState." stringByAppendingString:selected[@"id"]];
        id saved = [NSUserDefaults.standardUserDefaults objectForKey:self->_stateKey];
        if (saved)
        {
          CFPropertyListRef state = (__bridge CFPropertyListRef)saved;
          AudioUnitSetProperty(self->_unit, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0, &state, sizeof(state));
        }
        const auto editor = MakeEditor(self->_unit);
        const NSSize editorSize = editor.view.frame.size;
        self->_editorFactory = editor.factory;
        self->_editorScroll.hasVerticalScroller = YES;
        self->_editorScroll.documentView = editor.view;
        if (self->_appearanceChoice >= 0)
          editor.view.appearance = self->_appearanceChoice == 0 ? nil :
            [NSAppearance appearanceNamed:self->_appearanceChoice == 1 ? NSAppearanceNameAqua : NSAppearanceNameDarkAqua];
        self->_editorLabel.stringValue = editor.factory ? @"Plugin editor" : @"Generic Audio Unit controls";
        self->_status.stringValue = self->_input ? @"Adjust the controls, then render or loop the WAV."
                                                  : @"Choose a mono or stereo WAV to render or loop.";
        NSScreen* screen = self->_window.screen ?: NSScreen.mainScreen;
        if (screen)
          [self fitWindowToEditor:editorSize within:screen.visibleFrame];
        [self showEditorHeader];
      }
      else
      {
        self->_editorLabel.stringValue = @"Plugin controls";
        self->_status.stringValue = error.localizedDescription ?: @"Could not open the effect.";
      }
      [self updateActions];
      if (reply)
        reply(self->_unit ? selected : nil, self->_unit ? nil : self->_status.stringValue);
    });
  }];
}

- (void)chooseFile:(id)sender
{
  NSOpenPanel* panel = [NSOpenPanel openPanel];
  panel.allowedContentTypes = @[UTTypeWAV];
  panel.directoryURL = [NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"sounds"]
                                  isDirectory:YES];
  [panel beginSheetModalForWindow:_window completionHandler:^(NSModalResponse response) {
    if (response != NSModalResponseOK || self->_busy || self->_loading)
      return;
    [self discardPreview];
    [self setInputFile:panel.URL];
    if (self->_unit)
      self->_status.stringValue = @"Adjust the controls, then render the selected WAV.";
    [self updateActions];
  }];
}

- (void)setInputFile:(NSURL*)url
{
  _input = url;
  _fileLabel.stringValue = url.lastPathComponent;
  _fileLabel.toolTip = url.path;
}

- (void)chooseKeyFile:(id)sender
{
  NSOpenPanel* panel = [NSOpenPanel openPanel];
  panel.allowedContentTypes = @[UTTypeWAV];
  panel.directoryURL = _input.URLByDeletingLastPathComponent;
  [panel beginSheetModalForWindow:_window completionHandler:^(NSModalResponse response) {
    if (response == NSModalResponseOK && !self->_busy && !self->_loading)
    {
      self->_key = panel.URL;
      self->_keyLabel.stringValue = panel.URL.lastPathComponent;
      self->_keyLabel.toolTip = panel.URL.path;
      [self updateActions];
    }
  }];
}

- (void)clearKeyFile:(id)sender
{
  _key = nil;
  _keyLabel.stringValue = @"No offline key selected";
  _keyLabel.toolTip = nil;
  [self updateActions];
}

- (void)render:(id)sender
{
  UInt32 buses = 0, size = sizeof(buses);
  NSURL* key = _unit && AudioUnitGetProperty(_unit,kAudioUnitProperty_ElementCount,kAudioUnitScope_Input,0,&buses,&size) == noErr &&
    buses >= 2 ? _key : nil;
  [self renderURL:_input blockFrames:0 tail:nil key:key reply:nil];
}

- (void)renderURL:(NSURL*)input blockFrames:(UInt32)blockFrames tail:(NSNumber*)tail key:(NSURL*)key reply:(MCPReply)reply
{
  VST3Host* vst3 = nullptr;
#if HARNESS_VST3
  vst3 = _vst3.get();
#endif
  if (_busy || _loading || (!_unit && !vst3) || !input || _liveAudio.running || _requestingInput)
  {
    if (reply)
      reply(nil, @"Select an effect and a WAV, and stop active monitoring or playback before rendering.");
    return;
  }
  if (key && !vst3)
  {
    UInt32 buses = 0, size = sizeof(buses);
    if (AudioUnitGetProperty(_unit,kAudioUnitProperty_ElementCount,kAudioUnitScope_Input,0,&buses,&size) ||
        buses < 2)
    {
      if (reply)
        reply(nil, @"The selected Audio Unit has no separate sidechain input.");
      return;
    }
  }
  [_window makeFirstResponder:nil];
  [self discardPreview];
  [self setInputFile:input];
  [_automation invalidate];
  _busy = YES;
  [self updateActions];
  _status.stringValue = @"Rendering offline…";
  const auto unit = _unit;
  NSString* name = _effects[_plugins.indexOfSelectedItem].name;
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    NSError* error = nil;
    OfflineRenderStats stats;
    const auto tailSeconds = tail ? std::optional<double>(tail.doubleValue) : std::nullopt;
    NSURL* result = RenderWave(unit, self->_nextSampleTime, input, name, &error, blockFrames, &stats, tailSeconds, nil, key, {}, vst3);
    dispatch_async(dispatch_get_main_queue(), ^{
      self->_busy = NO;
      self->_output = result;
      self->_status.stringValue = result
        ? [NSString stringWithFormat:@"Saved %@ to ~/sounds. Render again after changing controls.", result.lastPathComponent]
        : error.localizedDescription ?: @"Rendering failed.";
      [self updateActions];
      if (reply)
        reply(result ? @{@"path": result.path, @"stats": @{
          @"sample_rate": @(stats.sampleRate), @"channels": @(stats.channels),
          @"block_frames": @(stats.blockFrames), @"input_frames": @(stats.inputFrames),
          @"tail_frames": @(stats.tailFrames), @"blocks": @(stats.blocks),
          @"render_ms": @(stats.renderMilliseconds), @"median_block_us": @(stats.medianBlockMicroseconds),
          @"p99_block_us": @(stats.p99BlockMicroseconds), @"max_block_us": @(stats.maxBlockMicroseconds),
          @"peak": @(stats.outputPeak), @"rms": @(stats.outputRms),
          @"nonfinite_samples": @(stats.nonfiniteSamples),
          @"key_frames_read": @(stats.keyFramesRead),
          @"measured_blocks": @(stats.measuredBlocks), @"deadline_misses": @(stats.deadlineMisses),
          @"deadline_miss_rate": @(stats.measuredBlocks
            ? static_cast<double>(stats.deadlineMisses) / stats.measuredBlocks : 0)}} : nil,
          result ? nil : self->_status.stringValue);
    });
  });
}

- (void)discardPreview
{
  [self stopPlayback:nil];
  _output = nil;
}

- (void)play:(NSURL*)url
{
  if (!url)
    return;
  [self stopPlayback:nil];
  NSError* error = nil;
  _player = [[AVAudioPlayer alloc] initWithContentsOfURL:url error:&error];
  _player.delegate = self;
  if ([_player play])
  {
    _mode = @"file";
    _playingFile = url;
    _playbackRange = @{@"through_effect": @NO, @"loop": @NO, @"start_seconds": @0};
    _status.stringValue = [NSString stringWithFormat:@"Playing %@.", url.lastPathComponent];
  }
  else
  {
    _player = nil;
    _status.stringValue = [NSString stringWithFormat:@"Playback unavailable. Check the audio device in System Settings → Sound → Output. %@", error.localizedDescription ?: @"You can still render WAV files."];
  }
  [self updateActions];
}

- (void)playDry:(id)sender { [self play:_input]; }
- (void)playWet:(id)sender { [self play:_output]; }

- (void)stopPlayback:(id)sender
{
  if (_mode || _requestingInput)
    _status.stringValue = @"Stopped.";
  ++_inputRequest;
  _requestingInput = NO;
  [_player stop];
  _player = nil;
  [_liveAudio stop];
  _mode = nil;
  _playingFile = nil;
  _playbackRange = nil;
  [self updateActions];
}

- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer*)player successfully:(BOOL)success
{
  if (player == _player)
  {
    [self stopPlayback:nil];
    if (!success)
      _status.stringValue = @"Playback stopped unexpectedly. Check the selected audio output device.";
  }
}

- (void)audioPlayerDecodeErrorDidOccur:(AVAudioPlayer*)player error:(NSError*)error
{
  if (player == _player)
  {
    [self stopPlayback:nil];
    _status.stringValue = error.localizedDescription ?: @"Could not decode the preview WAV.";
  }
}

- (void)loopFile:(id)sender
{
  double start = 0, end = 0;
  NSScanner* startScanner = [NSScanner scannerWithString:_loopStart.stringValue];
  NSScanner* endScanner = [NSScanner scannerWithString:_loopEnd.stringValue];
  BOOL hasEnd = _loopEnd.stringValue.length != 0;
  if (![startScanner scanDouble:&start] || !startScanner.isAtEnd ||
      (hasEnd && (![endScanner scanDouble:&end] || !endScanner.isAtEnd)))
  {
    _status.stringValue = @"Enter a numeric start and end in seconds. Leave end empty to use the end of the WAV.";
    return;
  }
  [self playURL:_input throughEffect:YES start:start end:hasEnd ? @(end) : nil loop:YES reply:nil];
}

- (void)playURL:(NSURL*)url throughEffect:(BOOL)wet start:(double)start end:(NSNumber*)end
           loop:(BOOL)loop reply:(MCPReply)reply
{
  if (_busy || _loading || !url || (wet && !_unit))
  {
    if (reply)
      reply(nil, @"Select a file and, for processed playback, an effect.");
    return;
  }
  [self stopPlayback:nil];
  NSError* error = nil;
  __weak HarnessApp* weakSelf = self;
  BOOL started = [_liveAudio playURL:url effect:wet ? _effectNode : nil start:start end:end loop:loop finished:^{
    [weakSelf stopPlayback:nil];
  } error:&error];
  if (started)
  {
    _mode = loop ? @"loop" : @"file";
    _playingFile = url;
    _playbackRange = @{@"loop": @(loop), @"through_effect": @(wet), @"start_seconds": @(start),
                       @"end_seconds": end ?: NSNull.null};
    _status.stringValue = [NSString stringWithFormat:@"%@ %@%@.", loop ? @"Looping" : @"Playing",
                           url.lastPathComponent, wet ? @" through the effect" : @""];
  }
  else
    _status.stringValue = error.localizedDescription ?: @"Could not start playback.";
  [self updateActions];
  if (reply)
    reply(started ? [self transportStatus] : nil, started ? nil : _status.stringValue);
}

- (void)monitorInput:(id)sender
{
  if ([_mode isEqualToString:@"input"])
    [self stopPlayback:nil];
  else
    [self startInputWithReply:nil];
}

- (void)startInputWithReply:(MCPReply)reply
{
  if (_busy || _loading || !_unit || _requestingInput)
  {
    if (reply)
      reply(nil, @"Select an effect and wait for any current operation to finish.");
    return;
  }
  if ([_mode isEqualToString:@"input"])
  {
    if (reply)
      reply([self transportStatus], nil);
    return;
  }
  [self stopPlayback:nil];
  _requestingInput = YES;
  [self updateActions];
  const NSUInteger request = _inputRequest;
  void (^complete)(BOOL) = ^(BOOL granted) {
    dispatch_async(dispatch_get_main_queue(), ^{
      if (request != self->_inputRequest)
      {
        if (reply)
          reply(nil, @"Input monitoring request was canceled.");
        return;
      }
      self->_requestingInput = NO;
      NSError* error = nil;
      BOOL started = granted && [self->_liveAudio startInputWithEffect:self->_effectNode error:&error];
      if (started)
        self->_mode = @"input";
      self->_status.stringValue = started ? @"Monitoring live input. Use headphones to avoid feedback."
        : granted ? (error.localizedDescription ?: @"Could not open live input.")
                  : @"Allow Audio Unit Harness in System Settings → Privacy & Security → Microphone.";
      [self updateActions];
      if (reply)
        reply(started ? [self transportStatus] : nil, started ? nil : self->_status.stringValue);
    });
  };
  switch ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio])
  {
    case AVAuthorizationStatusNotDetermined:
      _status.stringValue = @"Waiting for microphone permission…";
      [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:complete];
      break;
    case AVAuthorizationStatusAuthorized:
      complete(YES);
      break;
    default:
      complete(NO);
      break;
  }
}

- (NSDictionary*)transportStatus
{
  return @{@"mode": _mode ?: @"idle", @"busy": @(_busy || _loading || _requestingInput),
           @"playing_file": _playingFile.path ?: NSNull.null, @"range": _playbackRange ?: NSNull.null,
           @"input_file": _input.path ?: NSNull.null, @"output_file": _output.path ?: NSNull.null,
           @"live_render_stats": _liveAudio.renderStats ?: NSNull.null};
}

- (void)runTool:(NSString*)tool arguments:(NSDictionary*)arguments reply:(MCPReply)reply
{
  NSInteger index = _plugins.indexOfSelectedItem;
  BOOL hasEffect = _unit != nullptr;
#if HARNESS_VST3
  hasEffect = hasEffect || _vst3 != nullptr;
#endif
  NSDictionary* selected = hasEffect && index >= 0 ? EffectInfo(_effects[index]) : nil;
  if ([tool isEqualToString:@"status"])
  {
    NSMutableDictionary* status = [[self transportStatus] mutableCopy];
    status[@"plugin"] = selected ?: NSNull.null;
    NSMutableDictionary* automationStatus = [_automation.status mutableCopy];
    automationStatus[@"window_visible"] = @(_window.isVisible);
    automationStatus[@"window_minimized"] = @(_window.isMiniaturized);
    automationStatus[@"sheet_open"] = @(_window.attachedSheet != nil);
    status[@"ui_automation"] = automationStatus;
    status[@"recording"] = _recorder.status;
    reply(status, nil);
    return;
  }
  if ([tool isEqualToString:@"list_plugins"])
  {
    NSMutableArray* plugins = [NSMutableArray array];
    for (const auto& effect : _effects)
      [plugins addObject:EffectInfo(effect)];
    reply(@{@"plugins": plugins, @"selected": selected ?: NSNull.null}, nil);
    return;
  }
  if ([tool isEqualToString:@"stop_realtime"] || [tool isEqualToString:@"stop_playback"])
  {
    const BOOL input = [_mode isEqualToString:@"input"] || _requestingInput;
    if (input == [tool isEqualToString:@"stop_realtime"])
      [self stopPlayback:nil];
    reply([self transportStatus], nil);
    return;
  }
  if ([tool isEqualToString:@"recording_status"])
  {
    reply(_recorder.status, nil);
    return;
  }
  if ([tool isEqualToString:@"stop_recording"])
  {
    [_recorder stopWithReply:reply];
    return;
  }
  if (_busy || _loading)
  {
    reply(nil, @"The harness is opening an effect or rendering offline.");
    return;
  }
  if ([tool isEqualToString:@"ui_show_editor"] || [tool isEqualToString:@"ui_preset_name"])
  {
    if (!_automation.enabled)
    {
      reply(nil, @"Enable UI Automation in the harness window first.");
      return;
    }
    if ([tool isEqualToString:@"ui_show_editor"])
    {
      if (_window.isMiniaturized)
        [_window deminiaturize:nil];
      [NSApp unhide:nil];
      [_window makeKeyAndOrderFront:nil];
      [_automation invalidate];
      reply(@{@"visible": @(_window.isVisible), @"sheet_open": @(_window.attachedSheet != nil)}, nil);
      return;
    }
    NSString* name = arguments[@"name"];
    id submit = arguments[@"submit"];
    if (![name isKindOfClass:NSString.class] || !name.length ||
        [name lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 80 || (submit && !IsBoolean(submit)))
    {
      reply(nil, @"Provide a preset name of up to 80 UTF-8 bytes and an optional boolean submit value.");
      return;
    }
    NSWindow* formWindow = _window.attachedSheet ?: _window;
    NSView* form = _window.attachedSheet ? formWindow.contentView : _editorScroll.documentView;
    NSMutableArray<NSTextField*>* fields = [NSMutableArray array];
    NSMutableArray<NSButton*>* buttons = [NSMutableArray array];
    FindPresetControls(form, fields, buttons);
    if (fields.count != 1 || ([submit boolValue] && buttons.count != 1))
    {
      reply(nil, @"Open a preset name form with one editable Preset name field and, for submit, one Save button.");
      return;
    }
    NSTextField* field = fields.firstObject;
    [formWindow endEditingFor:field];
    field.stringValue = name;
    if ([submit boolValue])
      [buttons.firstObject performClick:nil];
    [_automation invalidate];
    reply(@{@"name": name, @"submitted": @([submit boolValue]), @"sheet_open": @(_window.attachedSheet != nil)}, nil);
    return;
  }
  if ([tool isEqualToString:@"send_midi"])
  {
    NSNumber* status = Number(arguments[@"status"]);
    NSNumber* data1 = Number(arguments[@"data1"]);
    NSNumber* data2 = Number(arguments[@"data2"]);
    if (!status || status.doubleValue != status.unsignedIntValue || status.unsignedIntValue < 128 ||
        status.unsignedIntValue > 239 || !data1 || data1.doubleValue != data1.unsignedIntValue ||
        data1.unsignedIntValue > 127 || !data2 || data2.doubleValue != data2.unsignedIntValue ||
        data2.unsignedIntValue > 127)
    {
      reply(nil, @"Use a MIDI channel status from 128 to 239 and two data bytes from 0 to 127.");
      return;
    }
    if (!_unit || !_liveAudio.running || (![_mode isEqualToString:@"input"] && ![_playbackRange[@"through_effect"] boolValue]))
    {
      reply(nil, @"Start processed playback through an Audio Unit before sending MIDI.");
      return;
    }
    const auto result = MusicDeviceMIDIEvent(_unit, status.unsignedIntValue, data1.unsignedIntValue,
                                              data2.unsignedIntValue, 0);
    if (result != noErr)
    {
      reply(nil, [NSString stringWithFormat:@"The Audio Unit rejected the MIDI message (%d).", result]);
      return;
    }
    reply(@{@"status": status, @"data1": data1, @"data2": data2}, nil);
    return;
  }
  if ([tool isEqualToString:@"ui_capture"])
  {
    [_automation captureEditor:_editorScroll.documentView reply:reply];
    return;
  }
  if ([tool isEqualToString:@"start_recording"])
  {
    [_recorder startEditor:_editorScroll.documentView arguments:arguments reply:reply];
    return;
  }
  if ([tool isEqualToString:@"ui_action"])
  {
    [_automation actOnEditor:_editorScroll.documentView arguments:arguments reply:reply];
    return;
  }
  if ([tool isEqualToString:@"select_plugin"])
  {
    NSString* requested = arguments[@"id"];
    if ([requested isEqual:selected[@"id"]])
      reply(selected, nil);
    else
    {
      for (std::size_t i = 0; i < _effects.size(); ++i)
      {
        if ([requested isEqual:EffectInfo(_effects[i])[@"id"]])
        {
          [self openEffectAtIndex:i reply:reply];
          return;
        }
      }
      reply(nil, @"Unknown plug-in ID. Run list_plugins first.");
    }
    return;
  }
  if ([tool isEqualToString:@"play_file"] || [tool isEqualToString:@"convert_file"])
  {
#if HARNESS_VST3
    if (_vst3 && [tool isEqualToString:@"play_file"] && [arguments[@"through_effect"] isEqual:@YES])
    {
      reply(nil, @"VST3 live playback is unavailable. Use convert_file for an offline render.");
      return;
    }
#endif
    id path = arguments[@"path"];
    NSURL* url = path ? FileURL(path) : _input;
    if (!url)
    {
      reply(nil, @"Provide the absolute path of a readable audio file or choose a WAV in the harness.");
      return;
    }
    if ([tool isEqualToString:@"convert_file"])
    {
      if (_recorder.active)
      {
        reply(nil, @"Stop recording before starting an offline render.");
        return;
      }
      NSNumber* block = Number(arguments[@"block_frames"]);
      NSNumber* tail = Number(arguments[@"tail_seconds"]);
      if ((arguments[@"block_frames"] && (!block || block.doubleValue != block.unsignedIntValue ||
          block.unsignedIntValue < 1 || block.unsignedIntValue > 4096)) ||
          (arguments[@"tail_seconds"] && (!tail || tail.doubleValue < 0)))
      {
        reply(nil, @"Block frames must be an integer from 1 to 4096 and tail seconds must be nonnegative.");
        return;
      }
      id keyPath = arguments[@"key_path"];
      NSURL* key = nil;
      if (!keyPath)
      {
        UInt32 buses = 0, size = sizeof(buses);
        if (_unit && AudioUnitGetProperty(_unit,kAudioUnitProperty_ElementCount,kAudioUnitScope_Input,0,&buses,&size) == noErr &&
            buses >= 2)
          key = _key;
      }
      else if (keyPath != NSNull.null && !(key = FileURL(keyPath)))
      {
        reply(nil, @"Provide an absolute path to a readable key WAV or null.");
        return;
      }
      [self renderURL:url blockFrames:block.unsignedIntValue tail:tail key:key reply:reply];
      return;
    }
    NSNumber* start = Number(arguments[@"start_seconds"]);
    NSNumber* end = Number(arguments[@"end_seconds"]);
    id loop = arguments[@"loop"];
    id wet = arguments[@"through_effect"];
    if ((arguments[@"start_seconds"] && !start) || (arguments[@"end_seconds"] && !end) ||
        (loop && !IsBoolean(loop)) || (wet && !IsBoolean(wet)))
    {
      reply(nil, @"Use numbers for the playback range and booleans for loop and through_effect.");
      return;
    }
    [self playURL:url throughEffect:[wet boolValue] start:start.doubleValue end:end loop:[loop boolValue] reply:reply];
    return;
  }
#if HARNESS_VST3
  if (_vst3)
  {
    if ([tool isEqualToString:@"start_realtime"])
    {
      reply(nil, @"VST3 input monitoring is unavailable in this harness.");
      return;
    }
    if ([tool isEqualToString:@"list_parameters"])
    {
      reply(@{@"plugin": selected, @"parameters": _vst3->parameters()}, nil);
      return;
    }
    NSNumber* idValue = Number(arguments[@"id"]);
    if (!idValue || idValue.doubleValue != idValue.unsignedIntValue)
    {
      reply(nil, @"Provide a valid numeric VST3 parameter ID.");
      return;
    }
    const auto id = idValue.unsignedIntValue;
    if ([tool isEqualToString:@"set_parameter"])
    {
      NSNumber* value = Number(arguments[@"value"]);
      NSDictionary* row = value ? _vst3->setParameter(id, value.doubleValue) : nil;
      reply(row, row ? nil : @"The VST3 controller rejected the normalized parameter value.");
      return;
    }
    NSDictionary* row = _vst3->parameter(id);
    reply(row, row ? nil : @"Unknown VST3 parameter ID. Run list_parameters first.");
    return;
  }
#endif
  if (!_unit)
  {
    reply(nil, @"Select an effect first.");
    return;
  }
  if ([tool isEqualToString:@"start_realtime"])
  {
    [self startInputWithReply:reply];
    return;
  }
  if ([tool isEqualToString:@"list_parameters"])
  {
    UInt32 size = 0;
    if (AudioUnitGetPropertyInfo(_unit, kAudioUnitProperty_ParameterList, kAudioUnitScope_Global,
                                0, &size, nullptr) != noErr || size % sizeof(AudioUnitParameterID))
    {
      reply(nil, @"Could not obtain the effect’s parameter list.");
      return;
    }
    std::vector<AudioUnitParameterID> ids(size / sizeof(AudioUnitParameterID));
    if (size && AudioUnitGetProperty(_unit, kAudioUnitProperty_ParameterList, kAudioUnitScope_Global,
                                     0, ids.data(), &size) != noErr)
    {
      reply(nil, @"Could not read the effect’s parameter list.");
      return;
    }
    NSMutableArray* parameters = [NSMutableArray array];
    for (std::size_t i = 0; i < size / sizeof(AudioUnitParameterID); ++i)
    {
      AudioUnitParameterInfo info{};
      UInt32 infoSize = sizeof(info);
      if (AudioUnitGetProperty(_unit, kAudioUnitProperty_ParameterInfo, kAudioUnitScope_Global,
                               ids[i], &info, &infoSize) == noErr)
        [parameters addObject:ParameterState(_unit, ids[i], info)];
    }
    reply(@{@"plugin": selected, @"parameters": parameters}, nil);
    return;
  }
  NSNumber* idValue = Number(arguments[@"id"]);
  if (!idValue || idValue.doubleValue != idValue.unsignedIntValue)
  {
    reply(nil, @"Provide a valid numeric Audio Unit parameter ID.");
    return;
  }
  const auto parameterID = idValue.unsignedIntValue;
  AudioUnitParameterInfo info{};
  UInt32 size = sizeof(info);
  if (AudioUnitGetProperty(_unit, kAudioUnitProperty_ParameterInfo, kAudioUnitScope_Global,
                           parameterID, &info, &size) != noErr)
  {
    reply(nil, @"Unknown global parameter ID. Run list_parameters first.");
    return;
  }
  if ([tool isEqualToString:@"set_parameter"])
  {
    NSNumber* value = Number(arguments[@"value"]);
    if (!value || value.doubleValue < info.minValue || value.doubleValue > info.maxValue ||
        !(info.flags & kAudioUnitParameterFlag_IsWritable))
    {
      ParameterName(info);
      reply(nil, @"The value is outside the parameter’s range or the parameter is read-only.");
      return;
    }
    AudioUnitParameter parameter{_unit, parameterID, kAudioUnitScope_Global, 0};
    if (const auto status = AUParameterSet(nullptr, nullptr, &parameter, value.floatValue, 0))
    {
      ParameterName(info);
      reply(nil, [NSString stringWithFormat:@"Could not set the parameter (Core Audio error %d).", status]);
      return;
    }
  }
  reply(ParameterState(_unit, parameterID, info), nil);
}

- (void)reveal:(id)sender
{
  if (_output)
    [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[_output]];
}
@end

#if HARNESS_VST3
static int RenderVST3Command(int argc, const char** argv)
{
  if (argc < 5 || argc > 8)
  {
    std::fprintf(stderr, "Usage: Audio Unit Harness --offline-vst3 MODULE WAV OUTPUT_DIRECTORY [REFERENCE|-] [PARAMETERS_JSON|-] [PASSES]\n");
    return 2;
  }
  const auto str = [&](int i) { return [NSString stringWithUTF8String:argv[i]]; };
  auto* module = str(2);
  auto* input = [NSURL fileURLWithPath:str(3)];
  auto* directory = [NSURL fileURLWithPath:str(4) isDirectory:YES];
  auto* key = argc > 5 && std::string_view(argv[5]) != "-" ? [NSURL fileURLWithPath:str(5)] : nil;
  NSString* error = nil;
  const auto host = VST3Host::Open({module, nil, nil, nil}, &error);
  if (!host)
  {
    std::fprintf(stderr, "%s\n", error.UTF8String ?: "Could not load VST3.");
    return 1;
  }
  if (argc > 6 && std::string_view(argv[6]) != "-")
  {
    auto* data = [NSData dataWithContentsOfFile:str(6)];
    id settings = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![settings isKindOfClass:NSDictionary.class])
    {
      std::fputs("Pass a JSON object of parameter IDs and normalized values.\n", stderr);
      return 2;
    }
    for (NSString* idText in settings)
    {
      auto* scanner = [NSScanner scannerWithString:idText];
      long long idValue = 0;
      auto* value = Number(settings[idText]);
      if (![scanner scanLongLong:&idValue] || !scanner.isAtEnd || idValue < 0 || idValue > UINT32_MAX ||
          !value || value.doubleValue < 0 || value.doubleValue > 1 ||
          !host->setParameter(static_cast<uint32_t>(idValue), value.doubleValue))
      {
        std::fprintf(stderr, "Could not set parameter %s.\n", idText.UTF8String);
        return 2;
      }
    }
  }
  int passes = argc > 7 ? str(7).intValue : 1;
  if (passes < 1 || passes > 20)
    return 2;
  SInt64 sampleTime = 0;
  NSMutableArray* results = [NSMutableArray array];
  for (int i = 0; i < passes; ++i)
  {
    @autoreleasepool
    {
      NSError* ioError = nil;
      OfflineRenderStats stats;
      auto* name = [NSString stringWithFormat:@"%@-%d", module.lastPathComponent.stringByDeletingPathExtension, i];
      auto* result = RenderWave(nullptr, sampleTime, input, name, &ioError, 256, &stats, 0., directory, key, {}, host.get());
      if (!result)
      {
        std::fprintf(stderr, "%s\n", ioError.localizedDescription.UTF8String ?: "Could not render VST3.");
        return 1;
      }
      [results addObject:@{@"path": result.path, @"render_ms": @(stats.renderMilliseconds),
                           @"p99_block_us": @(stats.p99BlockMicroseconds), @"deadline_misses": @(stats.deadlineMisses),
                           @"frames": @(stats.inputFrames), @"key_frames_read": @(stats.keyFramesRead)}];
    }
  }
  auto* data = [NSJSONSerialization dataWithJSONObject:@{@"runs": results, @"parameters": host->parameters()}
                                               options:0 error:nil];
  if (!data || std::fwrite(data.bytes, 1, data.length, stdout) != data.length)
    return 1;
  std::puts("");
  return 0;
}
#endif

int main(int argc, const char** argv)
{
  @autoreleasepool
  {
#if HARNESS_VST3
    if (argc > 1 && std::string_view(argv[1]) == "--offline-vst3")
      return RenderVST3Command(argc, argv);
#endif
    if(!RegisterLocalComponentFromEnvironment())return 2;
    NSApplication* application = NSApplication.sharedApplication;
    [application setActivationPolicy:NSApplicationActivationPolicyRegular];
    NSMenu* menuBar = [[NSMenu alloc] initWithTitle:@""];
    NSMenuItem* appMenuItem = [[NSMenuItem alloc] initWithTitle:@"" action:nil keyEquivalent:@""];
    [menuBar addItem:appMenuItem];
    NSMenu* appMenu = [[NSMenu alloc] initWithTitle:@"Audio Unit Harness"];
    [appMenu addItemWithTitle:@"Quit Audio Unit Harness" action:@selector(terminate:) keyEquivalent:@"q"];
    appMenuItem.submenu = appMenu;
    __attribute__((objc_precise_lifetime)) HarnessApp* delegate = [[HarnessApp alloc] init];
    NSMenuItem* fileItem = [[NSMenuItem alloc] initWithTitle:@"File" action:nil keyEquivalent:@""];
    NSMenu* fileMenu = [[NSMenu alloc] initWithTitle:@"File"];
    NSMenuItem* newInstance = [fileMenu addItemWithTitle:@"New Harness Instance"
      action:@selector(newHarnessInstance:) keyEquivalent:@"n"];
    newInstance.target = delegate;
    fileItem.submenu = fileMenu;
    [menuBar addItem:fileItem];
    NSMenuItem* editItem = [[NSMenuItem alloc] initWithTitle:@"Edit" action:nil keyEquivalent:@""];
    NSMenu* editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    [editMenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItemWithTitle:@"Delete" action:@selector(delete:) keyEquivalent:@""];
    [editMenu addItem:NSMenuItem.separatorItem];
    [editMenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    editItem.submenu = editMenu;
    [menuBar addItem:editItem];
    NSMenuItem* viewItem = [[NSMenuItem alloc] initWithTitle:@"Appearance" action:nil keyEquivalent:@""];
    NSMenu* viewMenu = [[NSMenu alloc] initWithTitle:@"Appearance"];
    NSArray<NSString*>* appearances = @[@"System", @"Light", @"Dark"];
    for (NSInteger index = 0; index < appearances.count; ++index)
    {
      NSMenuItem* item = [viewMenu addItemWithTitle:appearances[index] action:@selector(chooseAppearance:) keyEquivalent:@""];
      item.target = delegate;
      item.tag = index;
      item.state = index == 0 ? NSControlStateValueOn : NSControlStateValueOff;
    }
    viewItem.submenu = viewMenu;
    [menuBar addItem:viewItem];
    application.mainMenu = menuBar;
    application.delegate = delegate;
    [application run];
  }
}
