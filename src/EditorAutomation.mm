#import "EditorAutomation.h"
#import <Carbon/Carbon.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <objc/runtime.h>

#include <cmath>

namespace
{
NSDictionary* Tool(NSString* name, NSString* description, NSDictionary* properties, NSArray* required)
{
  return @{@"name": name, @"description": description, @"inputSchema": @{@"type": @"object",
    @"properties": properties, @"required": required, @"additionalProperties": @NO}};
}

CGRect ScreenRect(NSView* editor)
{
  if (!editor.window || !NSScreen.screens.firstObject)
    return CGRectNull;
  NSRect rect = [editor.window convertRectToScreen:[editor convertRect:editor.visibleRect toView:nil]];
  return CGRectMake(NSMinX(rect), NSMaxY(NSScreen.screens.firstObject.frame) - NSMaxY(rect),
                    NSWidth(rect), NSHeight(rect));
}

BOOL IsReady(NSView* editor)
{
  NSWindow* window = editor.window;
  return window && window.isVisible && !window.isMiniaturized && !window.attachedSheet &&
         !NSApp.modalWindow &&
         !NSIsEmptyRect(editor.visibleRect);
}

NSArray<NSDictionary*>* OnScreenWindows()
{
  return CFBridgingRelease(CGWindowListCopyWindowInfo(
    kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
}

CGRect WindowRect(NSDictionary* entry)
{
  CGRect result = CGRectNull;
  NSDictionary* bounds = entry[(__bridge NSString*)kCGWindowBounds];
  if (bounds)
    CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bounds, &result);
  return result;
}

NSDictionary<NSNumber*, NSValue*>* Popups(NSView* editor, CGRect editorRect, NSArray* windows)
{
  NSWindow* window = editor.window;
  NSMutableSet* childIDs = [NSMutableSet set];
  for (NSWindow* child in window.childWindows)
    if (child.isVisible && child != window.attachedSheet && !(child.styleMask & NSWindowStyleMaskTitled))
      [childIDs addObject:@(child.windowNumber)];

  NSMutableDictionary* popups = [NSMutableDictionary dictionary];
  const pid_t pid = NSProcessInfo.processInfo.processIdentifier;
  const CGRect vicinity = CGRectInset(editorRect, -32, -32);
  // Front-to-back enumeration. Only consider transient windows above this editor.
  for (NSDictionary* entry in windows)
  {
    NSNumber* idValue = entry[(__bridge NSString*)kCGWindowNumber];
    if (idValue.integerValue == window.windowNumber)
      break;
    if ([entry[(__bridge NSString*)kCGWindowOwnerPID] intValue] != pid)
      continue;
    const NSInteger level = [entry[(__bridge NSString*)kCGWindowLayer] integerValue];
    const CGRect bounds = WindowRect(entry);
    if (([childIDs containsObject:idValue] || (level >= CGWindowLevelForKey(kCGMainMenuWindowLevelKey) &&
        level <= CGWindowLevelForKey(kCGHelpWindowLevelKey))) && CGRectIntersectsRect(vicinity, bounds))
      popups[idValue] = [NSValue valueWithRect:bounds];
  }
  return popups;
}

NSDictionary* PixelRect(CGRect region, CGRect crop, double xScale, double yScale)
{
  return @{@"x": @((CGRectGetMinX(region) - CGRectGetMinX(crop)) * xScale),
           @"y": @((CGRectGetMinY(region) - CGRectGetMinY(crop)) * yScale),
           @"width": @(CGRectGetWidth(region) * xScale), @"height": @(CGRectGetHeight(region) * yScale)};
}

bool Numeric(id value, double& number)
{
  if (![value isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID())
    return false;
  number = [value doubleValue];
  return std::isfinite(number);
}

bool Modifiers(id argument, CGEventFlags& flags)
{
  if (!argument)
    return true;
  if (![argument isKindOfClass:NSArray.class])
    return false;
  NSDictionary* supported = @{@"shift": @(kCGEventFlagMaskShift), @"option": @(kCGEventFlagMaskAlternate),
                              @"command": @(kCGEventFlagMaskCommand), @"control": @(kCGEventFlagMaskControl)};
  for (id key in argument)
  {
    NSNumber* flag = [key isKindOfClass:NSString.class] ? supported[key] : nil;
    if (!flag)
      return false;
    flags |= flag.unsignedLongLongValue;
  }
  return true;
}

bool Post(CGEventRef event, CGEventFlags flags, NSNumber* window, CGPoint point)
{
  if (!event)
    return false;
  CGEventSetLocation(event, point);
  CGEventSetFlags(event, flags);
  if (window)
  {
    CGEventSetIntegerValueField(event, kCGMouseEventWindowUnderMousePointer, window.longLongValue);
    CGEventSetIntegerValueField(event, kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent, window.longLongValue);
  }
  CGEventPostToPid(NSProcessInfo.processInfo.processIdentifier, event);
  CFRelease(event);
  return true;
}

// AppKit controls that run their own event tracking loop need queued events. For
// custom graph/knob views with a paired down/up handler, deliver the synthetic
// gesture to the actual hit view and keep that target for the whole drag.
bool CustomImplementation(Class type, SEL selector)
{
  for (Class current = type; current && current != NSView.class && current != NSControl.class;
       current = class_getSuperclass(current))
  {
    NSString* bundle = [NSBundle bundleForClass:current].bundleIdentifier;
    if ([bundle hasPrefix:@"com.apple."]) break;
    Class parent = class_getSuperclass(current);
    if (parent && class_getMethodImplementation(current, selector) != class_getMethodImplementation(parent, selector))
      return true;
  }
  return false;
}

NSView* CustomMouseTarget(NSView* editor, CGPoint point, NSNumber* window)
{
  if (editor.window.windowNumber != window.integerValue) return nil;
  NSPoint screen = NSMakePoint(point.x, NSMaxY(NSScreen.screens.firstObject.frame) - point.y);
  NSPoint location = [editor.window convertPointFromScreen:screen];
  NSView* hit = [editor hitTest:[editor.superview convertPoint:location fromView:nil]];
  for (NSView* view = hit; view; view = view.superview)
  {
    if (CustomImplementation(view.class, @selector(mouseDown:)) && CustomImplementation(view.class, @selector(mouseUp:)))
      return view;
    if ([view isKindOfClass:NSControl.class] || [view isKindOfClass:NSTextView.class] || view == editor) break;
  }
  return nil;
}

bool PostMouse(CGEventType type, CGMouseButton button, CGPoint point,
               CGEventFlags flags, NSNumber* window, int clickCount = 1, NSView* target = nil)
{
  if (NSWindow* destination = [NSApp windowWithWindowNumber:window.integerValue])
  {
    NSEventType eventType;
    switch (type)
    {
      case kCGEventMouseMoved: eventType = NSEventTypeMouseMoved; break;
      case kCGEventLeftMouseDown: eventType = NSEventTypeLeftMouseDown; break;
      case kCGEventLeftMouseUp: eventType = NSEventTypeLeftMouseUp; break;
      case kCGEventLeftMouseDragged: eventType = NSEventTypeLeftMouseDragged; break;
      case kCGEventRightMouseDown: eventType = NSEventTypeRightMouseDown; break;
      case kCGEventRightMouseUp: eventType = NSEventTypeRightMouseUp; break;
      default: return false;
    }
    const NSPoint screen = NSMakePoint(point.x, NSMaxY(NSScreen.screens.firstObject.frame) - point.y);
    const NSPoint location = [destination convertPointFromScreen:screen];
    static NSInteger eventNumber = 0;
    NSEvent* event = [NSEvent mouseEventWithType:eventType location:location
      modifierFlags:static_cast<NSEventModifierFlags>(flags) timestamp:NSProcessInfo.processInfo.systemUptime
      windowNumber:destination.windowNumber context:nil eventNumber:++eventNumber
      clickCount:clickCount pressure:(type == kCGEventLeftMouseUp || type == kCGEventRightMouseUp) ? 0.0 : 1.0];
    if (!event)
      return false;
    if (target && target.window == destination)
    {
      switch (type)
      {
        case kCGEventLeftMouseDown: [target mouseDown:event]; return true;
        case kCGEventLeftMouseUp: [target mouseUp:event]; return true;
        case kCGEventLeftMouseDragged: [target mouseDragged:event]; return true;
        default: break;
      }
    }
    [NSApp postEvent:event atStart:NO];
    return true;
  }
  // Some native tracking windows are visible to WindowServer but have no public NSWindow.
  CGEventRef event = CGEventCreateMouseEvent(nullptr, type, point, button);
  if (!event)
    return false;
  CGEventSetIntegerValueField(event, kCGMouseEventClickState, clickCount);
  return Post(event, flags, window, point);
}

bool SendEditorKey(NSView* editor, unsigned short code, NSString* characters)
{
  NSWindow* window = editor.window;
  NSResponder* responder = window.firstResponder;
  if (![responder isKindOfClass:NSView.class] || ![(NSView*)responder isDescendantOf:editor])
    return false;

  NSEvent* down = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
    modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:window.windowNumber
    context:nil characters:characters charactersIgnoringModifiers:characters isARepeat:NO keyCode:code];
  NSEvent* up = [NSEvent keyEventWithType:NSEventTypeKeyUp location:NSZeroPoint
    modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:window.windowNumber
    context:nil characters:characters charactersIgnoringModifiers:characters isARepeat:NO keyCode:code];
  if (!down || !up)
    return false;
  [responder keyDown:down];
  [responder keyUp:up];
  return true;
}

bool IsDecimalText(id value)
{
  return [value isKindOfClass:NSString.class] && [value length] <= 24 &&
    [value rangeOfString:@"\\A-?(?:[0-9]+(?:\\.[0-9]*)?|\\.[0-9]+)\\z"
                options:NSRegularExpressionSearch].location != NSNotFound;
}
}

@interface HarnessVirtualPointer : NSView
@property(nonatomic) BOOL pressed;
@end

@implementation HarnessVirtualPointer
- (BOOL)isFlipped { return YES; }
- (NSView*)hitTest:(NSPoint)point { return nil; }
- (void)setPressed:(BOOL)pressed { _pressed = pressed; [self setNeedsDisplay:YES]; }
- (void)drawRect:(NSRect)dirtyRect
{
  if (_pressed)
  {
    [[NSColor colorWithRed:1 green:.26 blue:.16 alpha:.85] setStroke];
    NSBezierPath* ring = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(1,1,17,17)];
    ring.lineWidth = 2;
    [ring stroke];
  }
  NSBezierPath* arrow = [NSBezierPath bezierPath];
  [arrow moveToPoint:NSMakePoint(9,9)];
  [arrow lineToPoint:NSMakePoint(9,26)];
  [arrow lineToPoint:NSMakePoint(14,21)];
  [arrow lineToPoint:NSMakePoint(18,29)];
  [arrow lineToPoint:NSMakePoint(21,27)];
  [arrow lineToPoint:NSMakePoint(17,19)];
  [arrow lineToPoint:NSMakePoint(24,19)];
  [arrow closePath];
  [NSColor.whiteColor setFill]; [arrow fill];
  [NSColor.blackColor setStroke]; arrow.lineWidth = 1.5; [arrow stroke];
}
@end

NSArray<NSDictionary*>* EditorAutomationTools()
{
  NSDictionary* number = @{@"type": @"number"};
  return @[
    Tool(@"ui_capture", @"Capture the visible plug-in editor and its available popups. Returns an image and a coordinate token.", @{}, @[]),
    Tool(@"ui_action", @"Send a gesture to the harness process and draw its virtual pointer. Use pixels from the latest capture.",
         @{@"capture_id": @{@"type": @"string"},
           @"action": @{@"type": @"string", @"enum": @[@"hover", @"click", @"double_click", @"right_click", @"drag", @"scroll", @"escape", @"menu_key", @"editor_key", @"type_number"]},
           @"key": @{@"type": @"string", @"enum": @[@"up", @"down", @"left", @"right", @"return", @"tab", @"escape"]},
           @"text": @{@"type": @"string", @"maxLength": @24, @"description": @"Decimal text for the focused plug-in editor."},
           @"x": number, @"y": number, @"end_x": number, @"end_y": number,
           @"duration_ms": @{@"type": @"integer", @"minimum": @160, @"maximum": @5000, @"description": @"Drag duration; defaults to 800 ms."},
           @"delta_x": @{@"type": @"integer"}, @"delta_y": @{@"type": @"integer"},
           @"modifiers": @{@"type": @"array", @"items": @{@"enum": @[@"shift", @"option", @"command", @"control"]}}},
         @[@"capture_id", @"action"])
  ];
}

@implementation EditorAutomation
{
  BOOL _enabled;
  BOOL _capturing;
  BOOL _acting;
  NSUInteger _generation;
  NSString* _captureID;
  CGRect _editorRect;
  NSRect _visibleRect;
  CGRect _crop;
  CGSize _imageSize;
  NSDictionary<NSNumber*, NSValue*>* _popups;
  HarnessVirtualPointer* _pointer;
  NSUInteger _pointerActivity;
}

- (BOOL)isEnabled { return _enabled; }

- (void)setEnabled:(BOOL)enabled
{
  if (_enabled != enabled)
    [self invalidate];
  _enabled = enabled;
  if (!enabled) _pointer.hidden = YES;
}

- (void)invalidate
{
  ++_generation;
  _captureID = nil;
}

- (void)pointerAt:(CGPoint)point window:(NSNumber*)window pressed:(BOOL)pressed animate:(BOOL)animate completion:(dispatch_block_t)completion
{
  NSWindow* destination = [NSApp windowWithWindowNumber:window.integerValue];
  NSView* content = destination.contentView;
  if (!content)
  {
    if (completion) completion();
    return;
  }
  NSPoint screen = NSMakePoint(point.x, NSMaxY(NSScreen.screens.firstObject.frame) - point.y);
  NSPoint position = [content convertPoint:[destination convertPointFromScreen:screen] fromView:nil];
  NSPoint origin = NSMakePoint(position.x - 9, position.y - (content.isFlipped ? 9 : 23));
  if (!_pointer) _pointer = [[HarnessVirtualPointer alloc] initWithFrame:NSMakeRect(0,0,32,32)];
  const BOOL existing = _pointer.superview == content && !_pointer.hidden;
  if (_pointer.superview != content)
  {
    [_pointer removeFromSuperview];
    [content addSubview:_pointer positioned:NSWindowAbove relativeTo:nil];
  }
  _pointer.hidden = NO;
  _pointer.pressed = pressed;
  const NSUInteger activity = ++_pointerActivity;
  if (animate && existing)
  {
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext* context) {
      context.duration = .32;
      [self->_pointer.animator setFrameOrigin:origin];
    } completionHandler:^{ if (completion) completion(); }];
  }
  else
  {
    [_pointer setFrameOrigin:origin];
    if (completion) completion();
  }
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    if (activity == self->_pointerActivity) self->_pointer.hidden = YES;
  });
}

- (NSDictionary*)status
{
  BOOL supported = NO;
  if (@available(macOS 14.0, *))
    supported = YES;
  return @{@"enabled": @(_enabled), @"supported": @(supported),
           @"screen_recording": @(supported && CGPreflightScreenCaptureAccess()),
           @"accessibility": @(supported && CGPreflightPostEventAccess())};
}

- (void)requestPermissions
{
  if (!CGPreflightScreenCaptureAccess())
    CGRequestScreenCaptureAccess();
  else if (!CGPreflightPostEventAccess())
    CGRequestPostEventAccess();
}

- (NSString*)failureForEditor:(NSView*)editor
{
  if (@available(macOS 14.0, *))
  {
    if (!_enabled)
      return @"Enable UI Automation in the harness window first.";
    if (!IsReady(editor))
      return @"Open the harness and make its plug-in editor visible and unminimized.";
    return nil;
  }
  return @"Editor automation requires macOS 14 or later.";
}

- (void)captureEditor:(NSView*)editor reply:(MCPReply)reply
{
  NSString* failure = [self failureForEditor:editor];
  if (failure || !CGPreflightScreenCaptureAccess() || _capturing || _acting)
  {
    reply(nil, failure ?: (_capturing || _acting ? @"Wait for the current UI operation."
                                                  : @"Grant Screen Recording access to Audio Unit Harness."));
    return;
  }
  if (@available(macOS 14.0, *))
  {
    _capturing = YES;
    [self invalidate];
    const NSUInteger generation = _generation;
    const CGRect editorRect = ScreenRect(editor);
    const NSRect visibleRect = editor.visibleRect;
    NSNumber* mainID = @(editor.window.windowNumber);
    NSDictionary* popups = Popups(editor, editorRect, OnScreenWindows());

    [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:YES
                                                completionHandler:^(SCShareableContent* shareable, NSError* error) {
      NSMutableArray<SCWindow*>* included = [NSMutableArray array];
      NSMutableDictionary* capturedPopups = [NSMutableDictionary dictionary];
      const pid_t pid = NSProcessInfo.processInfo.processIdentifier;
      BOOL hasEditor = NO;
      CGRect crop = editorRect;
      for (SCWindow* window in shareable.windows)
      {
        if (window.owningApplication.processID != pid)
          continue;
        NSNumber* idValue = @(window.windowID);
        if ([idValue isEqual:mainID])
        {
          [included addObject:window];
          hasEditor = YES;
        }
        else if (popups[idValue])
        {
          [included addObject:window];
          capturedPopups[idValue] = popups[idValue];
          crop = CGRectUnion(crop, [((NSValue*)popups[idValue]) rectValue]);
        }
      }
      crop = CGRectIntegral(crop);
      SCDisplay* display = nil;
      for (SCDisplay* candidate in shareable.displays)
        if (CGRectContainsRect(candidate.frame, crop))
        {
          display = candidate;
          break;
        }
      if (!hasEditor || !display)
      {
        MCPOnUIRunLoop(^{
          self->_capturing = NO;
          reply(nil, error.localizedDescription ?: @"Keep the visible editor and popup on one display and retry.");
        });
        return;
      }
      SCContentFilter* filter = [[SCContentFilter alloc] initWithDisplay:display includingWindows:included];
      SCStreamConfiguration* configuration = [[SCStreamConfiguration alloc] init];
      configuration.sourceRect = CGRectOffset(crop, -display.frame.origin.x, -display.frame.origin.y);
      const double scale = MIN(MAX(1.0, filter.pointPixelScale),
                               2560.0 / MAX(crop.size.width, crop.size.height));
      configuration.width = static_cast<size_t>(std::ceil(crop.size.width * scale));
      configuration.height = static_cast<size_t>(std::ceil(crop.size.height * scale));
      configuration.showsCursor = NO;
      if (@available(macOS 14.2, *))
        configuration.includeChildWindows = NO;
      [SCScreenshotManager captureImageWithFilter:filter configuration:configuration
                               completionHandler:^(CGImageRef frame, NSError* screenshotError) {
        NSBitmapImageRep* bitmap = frame ? [[NSBitmapImageRep alloc] initWithCGImage:frame] : nil;
        NSData* PNG = [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        const CGSize imageSize = frame ? CGSizeMake(CGImageGetWidth(frame), CGImageGetHeight(frame)) : CGSizeZero;
        MCPOnUIRunLoop(^{
          self->_capturing = NO;
          if (!PNG || generation != self->_generation || !IsReady(editor) ||
              !CGRectEqualToRect(editorRect, ScreenRect(editor)) || !NSEqualRects(visibleRect, editor.visibleRect) ||
              ![popups isEqualToDictionary:Popups(editor, editorRect, OnScreenWindows())])
          {
            reply(nil, screenshotError.localizedDescription ?: @"The editor changed during capture. Capture it again.");
            return;
          }
          self->_captureID = NSUUID.UUID.UUIDString;
          self->_editorRect = editorRect;
          self->_visibleRect = visibleRect;
          self->_crop = crop;
          self->_imageSize = imageSize;
          self->_popups = [capturedPopups copy];
          const double xScale = imageSize.width / crop.size.width;
          const double yScale = imageSize.height / crop.size.height;
          NSMutableArray* regions = [NSMutableArray array];
          for (NSNumber* idValue in capturedPopups)
            [regions addObject:PixelRect([capturedPopups[idValue] rectValue], crop, xScale, yScale)];
          NSDictionary* metadata = @{@"capture_id": self->_captureID, @"width": @(imageSize.width),
            @"height": @(imageSize.height), @"coordinate_origin": @"top-left",
            @"editor": PixelRect(editorRect, crop, xScale, yScale), @"popups": regions,
            @"unavailable_popups": @(popups.count - capturedPopups.count)};
          reply(MCPImageResult(metadata, PNG), nil);
        });
      }];
    }];
  }
}

- (NSNumber*)targetAt:(CGPoint)point editor:(NSView*)editor
{
  for (NSNumber* popup in _popups)
    if (CGRectContainsPoint(_popups[popup].rectValue, point))
      return popup;
  if (CGRectContainsPoint(_editorRect, point))
    return @(editor.window.windowNumber);
  return nil;
}

- (BOOL)point:(CGPoint*)point x:(id)xArgument y:(id)yArgument
{
  double x = 0, y = 0;
  if (!Numeric(xArgument, x) || !Numeric(yArgument, y) || x < 0 || y < 0 ||
      x >= _imageSize.width || y >= _imageSize.height)
    return NO;
  *point = CGPointMake(_crop.origin.x + x * _crop.size.width / _imageSize.width,
                       _crop.origin.y + y * _crop.size.height / _imageSize.height);
  return YES;
}

- (void)actOnEditor:(NSView*)editor arguments:(NSDictionary*)arguments reply:(MCPReply)reply
{
  NSString* failure = [self failureForEditor:editor];
  if (failure || !CGPreflightPostEventAccess() || _capturing || _acting)
  {
    reply(nil, failure ?: (_capturing || _acting ? @"Wait for the current UI operation."
                                                  : @"Grant Accessibility access to Audio Unit Harness."));
    return;
  }
  if (!_captureID || ![_captureID isEqual:arguments[@"capture_id"]] ||
      !CGRectEqualToRect(_editorRect, ScreenRect(editor)) || !NSEqualRects(_visibleRect, editor.visibleRect))
  {
    reply(nil, @"Capture the editor again before sending input.");
    return;
  }
  NSString* kind = arguments[@"action"];
  CGEventFlags flags = 0;
  if (![kind isKindOfClass:NSString.class] || !Modifiers(arguments[@"modifiers"], flags))
  {
    reply(nil, @"Use a supported action and modifiers.");
    return;
  }
  CGPoint point = CGPointZero;
  if ([kind isEqualToString:@"editor_key"] || [kind isEqualToString:@"type_number"])
  {
    if (flags || _popups.count || Popups(editor, _editorRect, OnScreenWindows()).count)
    {
      reply(nil, @"Editor typing requires an inline field and no modifiers or open popups.");
      return;
    }

    bool sent = false;
    if ([kind isEqualToString:@"editor_key"])
    {
      id key = arguments[@"key"];
      NSDictionary* keys = @{@"return": @[@(kVK_Return), @"\r"], @"tab": @[@(kVK_Tab), @"\t"],
                             @"escape": @[@(kVK_Escape), @"\033"]};
      NSArray* event = [key isKindOfClass:NSString.class] ? keys[key] : nil;
      if (!event)
      {
        reply(nil, @"Use Return, Tab, or Escape for an editor key.");
        return;
      }
      sent = SendEditorKey(editor, [event[0] unsignedShortValue], event[1]);
    }
    else
    {
      NSString* value = arguments[@"text"];
      if (!IsDecimalText(value))
      {
        reply(nil, @"Supply decimal text with up to 24 characters.");
        return;
      }

      constexpr unsigned short digitKeys[] =
        {kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4,
         kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9};
      sent = true;
      for (NSUInteger index = 0; index < value.length && sent; ++index)
      {
        const unichar character = [value characterAtIndex:index];
        const unsigned short code = character == '-' ? kVK_ANSI_Minus :
                                    character == '.' ? kVK_ANSI_Period : digitKeys[character - '0'];
        sent = SendEditorKey(editor, code, [value substringWithRange:NSMakeRange(index, 1)]);
      }
    }
    [self invalidate];
    reply(sent ? @{@"action": kind} : nil, sent ? nil : @"Focus a field inside the plug-in editor and capture it again.");
    return;
  }
  if ([kind isEqualToString:@"escape"] || [kind isEqualToString:@"menu_key"])
  {
    NSDictionary* current = Popups(editor, _editorRect, OnScreenWindows());
    if (!current.count)
    {
      reply(nil, @"Menu keys are available while a plug-in popup is open.");
      return;
    }
    CGKeyCode keyCode = kVK_Escape;
    if ([kind isEqualToString:@"menu_key"])
    {
      NSDictionary* keys = @{@"up": @(kVK_UpArrow), @"down": @(kVK_DownArrow), @"left": @(kVK_LeftArrow),
                             @"right": @(kVK_RightArrow), @"return": @(kVK_Return)};
      id key = arguments[@"key"];
      NSNumber* code = [key isKindOfClass:NSString.class] ? keys[key] : nil;
      if (!code || ![_popups isEqualToDictionary:current])
      {
        reply(nil, @"Capture the open popup again and provide a supported menu key.");
        return;
      }
      keyCode = code.unsignedShortValue;
    }
    bool down = Post(CGEventCreateKeyboardEvent(nullptr, keyCode, true), 0, nil, point);
    bool up = Post(CGEventCreateKeyboardEvent(nullptr, keyCode, false), 0, nil, point);
    [self invalidate];
    reply(down && up ? @{@"action": kind} : nil, down && up ? nil : @"Could not create the keyboard event.");
    return;
  }
  if (![self point:&point x:arguments[@"x"] y:arguments[@"y"]])
  {
    reply(nil, @"Provide x and y within the screenshot.");
    return;
  }
  NSNumber* window = [self targetAt:point editor:editor];
  if (!window || (window.integerValue != editor.window.windowNumber &&
      ![_popups[window] isEqual:Popups(editor, _editorRect, OnScreenWindows())[window]]))
  {
    reply(nil, @"The coordinate is outside the visible editor or its captured popups.");
    return;
  }
  if ([kind isEqualToString:@"drag"])
  {
    CGPoint end;
    double duration = 800;
    if (![self point:&end x:arguments[@"end_x"] y:arguments[@"end_y"]] ||
        ![window isEqual:[self targetAt:end editor:editor]] ||
        (arguments[@"duration_ms"] && (!Numeric(arguments[@"duration_ms"], duration) ||
          duration < 160 || duration > 5000 || std::trunc(duration) != duration)))
    {
      reply(nil, @"Start and end the drag inside the same visible editor region and use a duration of 160–5000 ms.");
      return;
    }
    [self dragFrom:point to:end window:window editor:editor flags:flags duration:duration reply:reply];
    return;
  }

  bool sent = false;
  if ([kind isEqualToString:@"hover"])
  {
    if (window.integerValue == editor.window.windowNumber)
      [self pointerAt:point window:window pressed:NO animate:YES completion:nil];
    sent = PostMouse(kCGEventMouseMoved, kCGMouseButtonLeft, point, flags, window);
  }
  else if ([kind isEqualToString:@"scroll"])
  {
    double dx = 0, dy = 0;
    if ((arguments[@"delta_x"] && !Numeric(arguments[@"delta_x"], dx)) ||
        (arguments[@"delta_y"] && !Numeric(arguments[@"delta_y"], dy)) ||
        std::abs(dx) > 100 || std::abs(dy) > 100 || std::trunc(dx) != dx || std::trunc(dy) != dy)
    {
      reply(nil, @"Scroll deltas must be integer line counts between -100 and 100.");
      return;
    }
    sent = Post(CGEventCreateScrollWheelEvent(nullptr, kCGScrollEventUnitLine, 2,
                                            static_cast<int32_t>(dy), static_cast<int32_t>(dx)), flags, window, point);
  }
  else if ([@[@"click", @"double_click", @"right_click"] containsObject:kind])
  {
    const BOOL right = [kind isEqualToString:@"right_click"];
    const auto button = right ? kCGMouseButtonRight : kCGMouseButtonLeft;
    const auto down = right ? kCGEventRightMouseDown : kCGEventLeftMouseDown;
    const auto up = right ? kCGEventRightMouseUp : kCGEventLeftMouseUp;
    const int clicks = [kind isEqualToString:@"double_click"] ? 2 : 1;
    const NSUInteger generation = _generation;
    const BOOL editorWindow = window.integerValue == editor.window.windowNumber;
    _acting = YES;
    dispatch_block_t click = ^{
      if (generation != self->_generation || !IsReady(editor))
      {
        self->_acting = NO;
        reply(nil, @"The editor changed before the click. Capture it again.");
        return;
      }
      NSView* target = right ? nil : CustomMouseTarget(editor, point, window);
      if (editorWindow) [self pointerAt:point window:window pressed:YES animate:NO completion:nil];
      bool delivered = true;
      for (int i = 1; i <= clicks; ++i)
      {
        const bool pressed = PostMouse(down, button, point, flags, window, i, target);
        const bool released = PostMouse(up, button, point, flags, window, i, target);
        delivered = delivered && pressed && released;
      }
      [self invalidate];
      self->_acting = NO;
      if (editorWindow)
      {
        const NSUInteger activity = self->_pointerActivity;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
          if (activity == self->_pointerActivity) self->_pointer.pressed = NO;
        });
      }
      reply(delivered ? @{@"action": kind, @"delivery": target ? @"view" : @"event_queue",
        @"target_view": target ? NSStringFromClass(target.class) : @""} : nil,
        delivered ? nil : @"Could not create the input event.");
    };
    if (editorWindow) [self pointerAt:point window:window pressed:NO animate:YES completion:click];
    else click();
    return;
  }
  else
  {
    reply(nil, @"Unknown editor action.");
    return;
  }
  [self invalidate];
  reply(sent ? @{@"action": kind} : nil, sent ? nil : @"Could not create the input event.");
}

- (void)dragFrom:(CGPoint)start to:(CGPoint)end window:(NSNumber*)window
          editor:(NSView*)editor flags:(CGEventFlags)flags duration:(double)duration reply:(MCPReply)reply
{
  _acting = YES;
  const NSUInteger generation = _generation;
  const BOOL editorWindow = window.integerValue == editor.window.windowNumber;
  dispatch_block_t begin = ^{
    if (generation != self->_generation || !IsReady(editor))
    {
      self->_acting = NO;
      reply(nil, @"The editor changed before the drag. Capture it again.");
      return;
    }
    NSView* target = CustomMouseTarget(editor, start, window);
    if (!PostMouse(kCGEventLeftMouseDown, kCGMouseButtonLeft, start, flags, window, 1, target))
    {
      self->_acting = NO;
      reply(nil, @"Could not begin the drag.");
      return;
    }
    if (editorWindow) [self pointerAt:start window:window pressed:YES animate:NO completion:nil];
    [self invalidate];
    const int steps = MAX(10, static_cast<int>(std::ceil(duration / 16)));
    [self dragStep:1 count:steps from:start to:end last:start window:window editor:editor target:target flags:flags
        generation:self->_generation reply:reply];
  };
  if (editorWindow) [self pointerAt:start window:window pressed:NO animate:YES completion:begin];
  else begin();
}

- (void)dragStep:(int)step count:(int)steps from:(CGPoint)start to:(CGPoint)end last:(CGPoint)last
           window:(NSNumber*)window editor:(NSView*)editor target:(NSView*)target flags:(CGEventFlags)flags
       generation:(NSUInteger)generation reply:(MCPReply)reply
{
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 16 * NSEC_PER_MSEC),
                 dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
    MCPOnUIRunLoop(^{
      const double t = static_cast<double>(step) / steps;
      const double fraction = t * t * (3 - 2 * t);
      CGPoint point = CGPointMake(start.x + (end.x - start.x) * fraction, start.y + (end.y - start.y) * fraction);
      BOOL valid = self->_enabled && generation == self->_generation && IsReady(editor) &&
                   CGRectEqualToRect(self->_editorRect, ScreenRect(editor)) &&
                   NSEqualRects(self->_visibleRect, editor.visibleRect) &&
                   [window isEqual:[self targetAt:point editor:editor]];
      if (valid)
        valid = PostMouse(kCGEventLeftMouseDragged, kCGMouseButtonLeft, point, flags, window, 1, target);
      if (valid && window.integerValue == editor.window.windowNumber)
        [self pointerAt:point window:window pressed:YES animate:NO completion:nil];
      if (!valid || step == steps)
      {
        const bool released = PostMouse(kCGEventLeftMouseUp, kCGMouseButtonLeft, valid ? point : last, flags, window, 1, target);
        if (window.integerValue == editor.window.windowNumber)
          [self pointerAt:valid ? point : last window:window pressed:NO animate:NO completion:nil];
        self->_acting = NO;
        reply(valid && released ? @{@"action": @"drag", @"delivery": target ? @"view" : @"event_queue",
          @"target_view": target ? NSStringFromClass(target.class) : @""} : nil,
              valid && released ? nil : @"The drag was interrupted when the editor changed.");
        return;
      }
      [self dragStep:step + 1 count:steps from:start to:end last:point window:window editor:editor target:target flags:flags
          generation:generation reply:reply];
    });
  });
}
@end
