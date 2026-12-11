// Copyright 2013 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#import "flutter/shell/platform/darwin/macos/framework/Source/FlutterDisplayLink.h"

#import <AppKit/AppKit.h>
#import <OCMock/OCMock.h>

#include <numeric>

#include "flutter/fml/synchronization/waitable_event.h"
#import "flutter/shell/platform/darwin/macos/InternalFlutterSwift/InternalFlutterSwift.h"
#import "flutter/shell/platform/darwin/macos/framework/Source/FlutterVSyncWaiter.h"
#include "flutter/testing/testing.h"

// A display id that is not online, so CVDisplayLinkCreateWithCGDisplay fails for it
// with kCVReturnInvalidDisplay.
static const CGDirectDisplayID kOfflineDisplayID = 0x0BADF00D;

// A window whose screen can be replaced, to stand in for a window that AppKit has
// moved to another screen.
@interface ScreenOverrideWindow : NSWindow

@property(nonatomic, nullable) NSScreen* screenOverride;

@end

@implementation ScreenOverrideWindow

- (NSScreen*)screen {
  if (self.screenOverride != nil) {
    return self.screenOverride;
  }
  return [super screen];
}

@end

static NSScreen* CreateOfflineScreen() {
  id screen = OCMClassMock([NSScreen class]);
  OCMStub([screen deviceDescription]).andReturn(@{@"NSScreenNumber" : @(kOfflineDisplayID)});
  return screen;
}

@interface TestDisplayLinkDelegate : NSObject <FlutterDisplayLinkDelegate> {
  void (^_block)(CFTimeInterval timestamp, CFTimeInterval targetTimestamp);
}

- (instancetype)initWithBlock:(void (^)(CFTimeInterval timestamp,
                                        CFTimeInterval targetTimestamp))block;

@end

@implementation TestDisplayLinkDelegate
- (instancetype)initWithBlock:(void (^__strong)(CFTimeInterval, CFTimeInterval))block {
  if (self = [super init]) {
    _block = block;
  }
  return self;
}

- (void)onDisplayLink:(CFTimeInterval)timestamp targetTimestamp:(CFTimeInterval)targetTimestamp {
  _block(timestamp, targetTimestamp);
}

@end

class FlutterDisplayLinkTest : public testing::Test {
 public:
  void SetUp() override { [FlutterRunLoop ensureMainLoopInitialized]; }
};

TEST_F(FlutterDisplayLinkTest, ViewAddedToWindowFirst) {
  NSWindow* window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 100, 100)
                                                 styleMask:NSWindowStyleMaskTitled
                                                   backing:NSBackingStoreNonretained
                                                     defer:NO];
  NSView* view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];
  [window setContentView:view];

  __block BOOL signalled = NO;

  TestDisplayLinkDelegate* delegate = [[TestDisplayLinkDelegate alloc]
      initWithBlock:^(CFTimeInterval timestamp, CFTimeInterval targetTimestamp) {
        signalled = YES;
      }];

  FlutterDisplayLink* displayLink = [FlutterDisplayLink displayLinkWithView:view];
  displayLink.delegate = delegate;
  displayLink.paused = NO;

  while (!signalled) {
    [FlutterRunLoop.mainRunLoop pollFlutterMessagesOnce];
  }

  [displayLink invalidate];
}

TEST_F(FlutterDisplayLinkTest, ViewAddedToWindowLater) {
  NSView* view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];

  __block BOOL signalled = NO;

  TestDisplayLinkDelegate* delegate = [[TestDisplayLinkDelegate alloc]
      initWithBlock:^(CFTimeInterval timestamp, CFTimeInterval targetTimestamp) {
        signalled = YES;
      }];

  FlutterDisplayLink* displayLink = [FlutterDisplayLink displayLinkWithView:view];
  displayLink.delegate = delegate;
  displayLink.paused = NO;

  NSWindow* window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 100, 100)
                                                 styleMask:NSWindowStyleMaskTitled
                                                   backing:NSBackingStoreNonretained
                                                     defer:NO];
  [window setContentView:view];

  while (!signalled) {
    [FlutterRunLoop.mainRunLoop pollFlutterMessagesOnce];
  }

  [displayLink invalidate];
}

TEST_F(FlutterDisplayLinkTest, ViewRemovedFromWindow) {
  NSWindow* window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 100, 100)
                                                 styleMask:NSWindowStyleMaskTitled
                                                   backing:NSBackingStoreNonretained
                                                     defer:NO];
  NSView* view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];
  [window setContentView:view];

  __block BOOL signalled = NO;

  TestDisplayLinkDelegate* delegate = [[TestDisplayLinkDelegate alloc]
      initWithBlock:^(CFTimeInterval timestamp, CFTimeInterval targetTimestamp) {
        signalled = YES;
      }];

  FlutterDisplayLink* displayLink = [FlutterDisplayLink displayLinkWithView:view];
  displayLink.delegate = delegate;
  displayLink.paused = NO;

  while (!signalled) {
    [FlutterRunLoop.mainRunLoop pollFlutterMessagesOnce];
  }
  displayLink.paused = YES;

  signalled = false;

  displayLink.paused = NO;

  [window setContentView:nil];

  CFTimeInterval start = CACurrentMediaTime();
  while (CACurrentMediaTime() < start + 0.1) {
    [FlutterRunLoop.mainRunLoop pollFlutterMessagesOnce];
  }

  EXPECT_FALSE(signalled);

  [displayLink invalidate];
}

TEST_F(FlutterDisplayLinkTest, CVDisplayLinkInterval) {
  CVDisplayLinkRef link;
  CVDisplayLinkCreateWithCGDisplay(CGMainDisplayID(), &link);
  __block CFTimeInterval last = 0;
  auto intervals = std::make_shared<std::vector<CFTimeInterval>>();
  auto event = std::make_shared<fml::AutoResetWaitableEvent>();
  CVDisplayLinkSetOutputHandler(
      link, ^(CVDisplayLinkRef displayLink, const CVTimeStamp* inNow,
              const CVTimeStamp* inOutputTime, CVOptionFlags flagsIn, CVOptionFlags* flagsOut) {
        if (last != 0) {
          intervals->push_back(CACurrentMediaTime() - last);
        }
        last = CACurrentMediaTime();
        if (intervals->size() == 10) {
          event->Signal();
        }
        return 0;
      });

  CVDisplayLinkStart(link);
  event->Wait();
  CVDisplayLinkStop(link);
  CVDisplayLinkRelease(link);
  CFTimeInterval average = std::reduce(intervals->begin(), intervals->end()) / intervals->size();
  CFTimeInterval max = *std::max_element(intervals->begin(), intervals->end());
  CFTimeInterval min = *std::min_element(intervals->begin(), intervals->end());
  NSLog(@"CVDisplayLink Interval: Average: %fs, Max: %fs, Min: %fs", average, max, min);
}

TEST_F(FlutterDisplayLinkTest, NoRefreshPeriodForOfflineDisplay) {
  CVDisplayLinkRef link = nullptr;
  ASSERT_EQ(CVDisplayLinkCreateWithCGDisplay(kOfflineDisplayID, &link), kCVReturnInvalidDisplay);

  ScreenOverrideWindow* window =
      [[ScreenOverrideWindow alloc] initWithContentRect:NSMakeRect(0, 0, 100, 100)
                                              styleMask:NSWindowStyleMaskTitled
                                                backing:NSBackingStoreNonretained
                                                  defer:NO];
  window.screenOverride = CreateOfflineScreen();
  NSView* view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];
  [window setContentView:view];

  FlutterDisplayLink* displayLink = [FlutterDisplayLink displayLinkWithView:view];

  EXPECT_EQ(displayLink.nominalOutputRefreshPeriod, 0.0);

  [displayLink invalidate];
}

// A frame request made after the window moved to a display without a CVDisplayLink
// must still be answered: a request that is never answered stops the engine from
// producing frames for good.
TEST_F(FlutterDisplayLinkTest, VSyncArrivesAfterWindowMovesToOfflineDisplay) {
  ScreenOverrideWindow* window =
      [[ScreenOverrideWindow alloc] initWithContentRect:NSMakeRect(0, 0, 100, 100)
                                              styleMask:NSWindowStyleMaskTitled
                                                backing:NSBackingStoreNonretained
                                                  defer:NO];
  NSView* view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];
  [window setContentView:view];

  FlutterDisplayLink* displayLink = [FlutterDisplayLink displayLinkWithView:view];

  const uintptr_t kWarmUpBaton = 0xFFFFFFFF;
  __block uintptr_t lastBaton = 0;
  FlutterVSyncWaiter* waiter = [[FlutterVSyncWaiter alloc]
      initWithDisplayLink:displayLink
                    block:^(CFTimeInterval timestamp, CFTimeInterval targetTimestamp,
                            uintptr_t baton) {
                      lastBaton = baton;
                    }];
  [waiter waitForVSync:kWarmUpBaton];

  // The waiter pauses the display link once the first vsync has given it the phase.
  CFTimeInterval start = CACurrentMediaTime();
  while (!displayLink.paused && CACurrentMediaTime() < start + 1.0) {
    [FlutterRunLoop.mainRunLoop pollFlutterMessagesOnce];
  }
  ASSERT_TRUE(displayLink.paused);

  window.screenOverride = CreateOfflineScreen();
  [[NSNotificationCenter defaultCenter] postNotificationName:NSWindowDidChangeScreenNotification
                                                      object:window];

  [waiter waitForVSync:1];

  start = CACurrentMediaTime();
  while (lastBaton != 1 && CACurrentMediaTime() < start + 1.0) {
    [FlutterRunLoop.mainRunLoop pollFlutterMessagesOnce];
  }
  EXPECT_EQ(lastBaton, uintptr_t(1));

  [waiter invalidate];
}

// A running display link must still call back once after its window moved to a
// display without a CVDisplayLink. A vsync waiter whose view keeps requesting
// frames holds each request until the next callback, so with no callback no frame
// is produced until the window is on a display with a link again.
TEST_F(FlutterDisplayLinkTest, RunningLinkCallsBackAfterWindowMovesToOfflineDisplay) {
  ScreenOverrideWindow* window =
      [[ScreenOverrideWindow alloc] initWithContentRect:NSMakeRect(0, 0, 100, 100)
                                              styleMask:NSWindowStyleMaskTitled
                                                backing:NSBackingStoreNonretained
                                                  defer:NO];
  NSView* view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];
  [window setContentView:view];

  __block BOOL signalled = NO;

  TestDisplayLinkDelegate* delegate = [[TestDisplayLinkDelegate alloc]
      initWithBlock:^(CFTimeInterval timestamp, CFTimeInterval targetTimestamp) {
        signalled = YES;
      }];

  FlutterDisplayLink* displayLink = [FlutterDisplayLink displayLinkWithView:view];
  displayLink.delegate = delegate;
  displayLink.paused = NO;

  // The window moves before any message is processed, so a callback queued by the
  // link for the real display finds this link no longer registered for it.
  window.screenOverride = CreateOfflineScreen();
  [[NSNotificationCenter defaultCenter] postNotificationName:NSWindowDidChangeScreenNotification
                                                      object:window];

  CFTimeInterval start = CACurrentMediaTime();
  while (!signalled && CACurrentMediaTime() < start + 1.0) {
    [FlutterRunLoop.mainRunLoop pollFlutterMessagesOnce];
  }
  EXPECT_TRUE(signalled);

  [displayLink invalidate];
}
