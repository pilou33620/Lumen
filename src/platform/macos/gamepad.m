/**
 * @file src/platform/macos/gamepad.m
 * @brief Virtual gamepad implementation for macOS.
 * @details Emulates gamepad input via keyboard and mouse events.
 */
#import "gamepad.h"

#import <os/lock.h>

// Gamepad button bit flags (matching Moonlight/Sunshine protocol)
#define BUTTON_DPAD_UP 0x0001  ///< Dpad up input constant.
#define BUTTON_DPAD_DOWN 0x0002  ///< Dpad down input constant.
#define BUTTON_DPAD_LEFT 0x0004  ///< Dpad left input constant.
#define BUTTON_DPAD_RIGHT 0x0008  ///< Dpad right input constant.
#define BUTTON_START 0x0010  ///< Start input constant.
#define BUTTON_BACK 0x0020  ///< Back input constant.
#define BUTTON_LEFT_STICK 0x0040  ///< Left stick input constant.
#define BUTTON_RIGHT_STICK 0x0080  ///< Right stick input constant.
#define BUTTON_LB 0x0100  ///< Lb input constant.
#define BUTTON_RB 0x0200  ///< Rb input constant.
#define BUTTON_HOME 0x0400  ///< Home input constant.
#define BUTTON_A 0x1000  ///< A input constant.
#define BUTTON_B 0x2000  ///< B input constant.
#define BUTTON_X 0x4000  ///< X input constant.
#define BUTTON_Y 0x8000  ///< Y input constant.

/// Moonlight sends stick values only when they change, so a held stick is replayed at this rate.
static const uint64_t kMouseTickHz = 120;

@implementation MacOSGamepad {
  os_unfair_lock _mouseLock;  ///< Guards the fields below between the input thread and the timer.
  dispatch_source_t _mouseTimer;  ///< Exists only while the left stick is outside its deadzone.
  float _mouseX;  ///< Normalized stick x, deadzone applied.
  float _mouseY;  ///< Normalized stick y, deadzone applied.
  float _carryX;  ///< Sub-pixel x remainder kept between ticks.
  float _carryY;  ///< Sub-pixel y remainder kept between ticks.
}

+ (BOOL)isAvailable {
  // Keyboard/mouse emulation is always available
  return YES;
}

- (instancetype)initWithIndex:(int)index {
  self = [super init];
  if (self) {
    self.gamepadIndex = index;
    self.isConnected = YES;
    self.keyMapping = kDefaultGamepadMapping;
    self.leftStickDeadzone = 0.15f;
    self.rightStickDeadzone = 0.15f;
    self.mouseSensitivity = 15.0f;
    self.buttonState = 0;
    self.leftStickX = 0;
    self.leftStickY = 0;
    self.rightStickX = 0;
    self.rightStickY = 0;
    self.leftTrigger = 0;
    self.rightTrigger = 0;

    self.eventSource = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    if (!self.eventSource) {
      self.isConnected = NO;
      [self release];
      return nil;
    }

    NSLog(@"[MacOSGamepad] Gamepad %d connected (keyboard/mouse emulation mode)", index);
  }
  return self;
}

/**
 * @brief Dealloc for the macOS controller.
 */
- (void)dealloc {
  [self disconnect];
  if (self.eventSource) {
    CFRelease(self.eventSource);
  }
  [super dealloc];
}

- (void)disconnect {
  if (!self.isConnected) {
    return;
  }
  [self updateState:0 leftStickX:0 leftStickY:0 rightStickX:0 rightStickY:0 leftTrigger:0 rightTrigger:0];
  self.isConnected = NO;
  NSLog(@"[MacOSGamepad] Gamepad %d disconnected", self.gamepadIndex);
}

/**
 * @brief Normalize stick value for the macOS controller.
 * @param value Value.
 * @return Result of the controller operation.
 */
- (float)normalizeStickValue:(int16_t)value {
  // Normalize from -32768..32767 to -1.0..1.0
  return (float) value / 32767.0f;
}

/**
 * @brief Press key for the macOS controller.
 * @param keyCode Key code.
 */
- (void)pressKey:(int)keyCode {
  CGEventRef keyDown = CGEventCreateKeyboardEvent(self.eventSource, keyCode, true);
  CGEventPost(kCGHIDEventTap, keyDown);
  CFRelease(keyDown);
}

/**
 * @brief Release key for the macOS controller.
 * @param keyCode Key code.
 */
- (void)releaseKey:(int)keyCode {
  CGEventRef keyUp = CGEventCreateKeyboardEvent(self.eventSource, keyCode, false);
  CGEventPost(kCGHIDEventTap, keyUp);
  CFRelease(keyUp);
}

/**
 * @brief Handle button change for the macOS controller.
 * @param buttonMask Button mask.
 * @param keyCode Key code.
 * @param wasPressed Was pressed.
 * @param isPressed Is pressed.
 */
- (void)handleButtonChange:(uint16_t)buttonMask keyCode:(int)keyCode wasPressed:(BOOL)wasPressed isPressed:(BOOL)isPressed {
  if (isPressed && !wasPressed) {
    [self pressKey:keyCode];
  } else if (!isPressed && wasPressed) {
    [self releaseKey:keyCode];
  }
}

/**
 * @brief Store the left stick and start or stop the timer that moves the cursor.
 * @param x Normalized x, deadzone applied.
 * @param y Normalized y, deadzone applied.
 */
- (void)setMouseStickX:(float)x y:(float)y {
  dispatch_source_t stale = nil;
  os_unfair_lock_lock(&_mouseLock);
  _mouseX = x;
  _mouseY = y;
  const BOOL moving = x != 0 || y != 0;
  if (moving && !_mouseTimer) {
    _mouseTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0));
    if (_mouseTimer) {
      dispatch_source_set_timer(_mouseTimer, DISPATCH_TIME_NOW, NSEC_PER_SEC / kMouseTickHz, NSEC_PER_MSEC);
      // The handler retains self until the source is cancelled; disconnect cancels it before release.
      dispatch_source_set_event_handler(_mouseTimer, ^{
        [self mouseTick];
      });
      dispatch_resume(_mouseTimer);
    }
  } else if (!moving && _mouseTimer) {
    stale = _mouseTimer;
    _mouseTimer = nil;
    _carryX = 0;
    _carryY = 0;
  }
  os_unfair_lock_unlock(&_mouseLock);
  if (stale) {
    dispatch_source_cancel(stale);
    dispatch_release(stale);
  }
}

/**
 * @brief Move the cursor by one timer tick of the held stick.
 */
- (void)mouseTick {
  if (!self.isConnected) {
    return;
  }
  // mouseSensitivity is pixels per 1/60 s at full deflection.
  const float step = self.mouseSensitivity * 60.0f / (float) kMouseTickHz;
  os_unfair_lock_lock(&_mouseLock);
  const float fx = _mouseX * step + _carryX;
  const float fy = -_mouseY * step + _carryY;  // stick up is positive, screen y grows downward
  const int dx = (int) fx;
  const int dy = (int) fy;
  _carryX = fx - dx;
  _carryY = fy - dy;
  os_unfair_lock_unlock(&_mouseLock);
  if (dx != 0 || dy != 0) {
    [self moveMouseByX:dx y:dy];
  }
}

/**
 * @brief Post a cursor move, as a drag while a trigger holds a mouse button.
 * @param dx Pixels to the right.
 * @param dy Pixels downward.
 */
- (void)moveMouseByX:(int)dx y:(int)dy {
  // A mouse-moved event posted at the HID tap puts the cursor at its location, so it must carry
  // the target point (a zero location sent the cursor to the top-left corner on every move).
  CGEventRef current = CGEventCreate(NULL);
  CGPoint target = current ? CGEventGetLocation(current) : CGPointZero;
  if (current) {
    CFRelease(current);
  }
  CGDirectDisplayID display = CGMainDisplayID();
  uint32_t displayCount = 0;
  CGGetDisplaysWithPoint(target, 1, &display, &displayCount);
  const CGRect bounds = CGDisplayBounds(displayCount > 0 ? display : CGMainDisplayID());
  target.x = MIN(MAX(target.x + dx, CGRectGetMinX(bounds)), CGRectGetMaxX(bounds) - 1);
  target.y = MIN(MAX(target.y + dy, CGRectGetMinY(bounds)), CGRectGetMaxY(bounds) - 1);

  // Triggers are read from the input thread's last update; a one-tick lag is harmless.
  CGEventType type = kCGEventMouseMoved;
  CGMouseButton button = kCGMouseButtonLeft;
  if (self.rightTrigger > 127) {
    type = kCGEventLeftMouseDragged;
  } else if (self.leftTrigger > 127) {
    type = kCGEventRightMouseDragged;
    button = kCGMouseButtonRight;
  }
  CGEventRef moveEvent = CGEventCreateMouseEvent(self.eventSource, type, target, button);
  if (!moveEvent) {
    return;
  }
  CGEventSetIntegerValueField(moveEvent, kCGMouseEventDeltaX, dx);
  CGEventSetIntegerValueField(moveEvent, kCGMouseEventDeltaY, dy);
  CGEventPost(kCGHIDEventTap, moveEvent);
  CFRelease(moveEvent);
}

/**
 * @brief Mouse button for the macOS controller.
 * @param button Button.
 * @param pressed Pressed.
 */
- (void)mouseButton:(CGMouseButton)button pressed:(BOOL)pressed {
  CGEventType eventType;

  if (button == kCGMouseButtonLeft) {
    eventType = pressed ? kCGEventLeftMouseDown : kCGEventLeftMouseUp;
  } else if (button == kCGMouseButtonRight) {
    eventType = pressed ? kCGEventRightMouseDown : kCGEventRightMouseUp;
  } else {
    eventType = pressed ? kCGEventOtherMouseDown : kCGEventOtherMouseUp;
  }

  // Get current mouse position
  CGEventRef posEvent = CGEventCreate(self.eventSource);
  CGPoint mousePos = CGEventGetLocation(posEvent);
  CFRelease(posEvent);

  CGEventRef clickEvent = CGEventCreateMouseEvent(
    self.eventSource,
    eventType,
    mousePos,
    button
  );

  CGEventPost(kCGHIDEventTap, clickEvent);
  CFRelease(clickEvent);
}

- (void)updateState:(uint16_t)buttons
         leftStickX:(int16_t)lsX
         leftStickY:(int16_t)lsY
        rightStickX:(int16_t)rsX
        rightStickY:(int16_t)rsY
        leftTrigger:(uint8_t)lt
       rightTrigger:(uint8_t)rt {
  if (!self.isConnected) {
    return;
  }

  uint16_t oldButtons = self.buttonState;

  // Handle button presses
  [self handleButtonChange:BUTTON_A
                   keyCode:self.keyMapping.a_key
                wasPressed:(oldButtons & BUTTON_A)
                 isPressed:(buttons & BUTTON_A)];
  [self handleButtonChange:BUTTON_B
                   keyCode:self.keyMapping.b_key
                wasPressed:(oldButtons & BUTTON_B)
                 isPressed:(buttons & BUTTON_B)];
  [self handleButtonChange:BUTTON_X
                   keyCode:self.keyMapping.x_key
                wasPressed:(oldButtons & BUTTON_X)
                 isPressed:(buttons & BUTTON_X)];
  [self handleButtonChange:BUTTON_Y
                   keyCode:self.keyMapping.y_key
                wasPressed:(oldButtons & BUTTON_Y)
                 isPressed:(buttons & BUTTON_Y)];
  [self handleButtonChange:BUTTON_LB
                   keyCode:self.keyMapping.lb_key
                wasPressed:(oldButtons & BUTTON_LB)
                 isPressed:(buttons & BUTTON_LB)];
  [self handleButtonChange:BUTTON_RB
                   keyCode:self.keyMapping.rb_key
                wasPressed:(oldButtons & BUTTON_RB)
                 isPressed:(buttons & BUTTON_RB)];
  [self handleButtonChange:BUTTON_START
                   keyCode:self.keyMapping.start_key
                wasPressed:(oldButtons & BUTTON_START)
                 isPressed:(buttons & BUTTON_START)];
  [self handleButtonChange:BUTTON_BACK
                   keyCode:self.keyMapping.back_key
                wasPressed:(oldButtons & BUTTON_BACK)
                 isPressed:(buttons & BUTTON_BACK)];
  [self handleButtonChange:BUTTON_LEFT_STICK
                   keyCode:self.keyMapping.lstick_key
                wasPressed:(oldButtons & BUTTON_LEFT_STICK)
                 isPressed:(buttons & BUTTON_LEFT_STICK)];
  [self handleButtonChange:BUTTON_RIGHT_STICK
                   keyCode:self.keyMapping.rstick_key
                wasPressed:(oldButtons & BUTTON_RIGHT_STICK)
                 isPressed:(buttons & BUTTON_RIGHT_STICK)];

  // D-pad
  [self handleButtonChange:BUTTON_DPAD_UP
                   keyCode:self.keyMapping.dpad_up_key
                wasPressed:(oldButtons & BUTTON_DPAD_UP)
                 isPressed:(buttons & BUTTON_DPAD_UP)];
  [self handleButtonChange:BUTTON_DPAD_DOWN
                   keyCode:self.keyMapping.dpad_down_key
                wasPressed:(oldButtons & BUTTON_DPAD_DOWN)
                 isPressed:(buttons & BUTTON_DPAD_DOWN)];
  [self handleButtonChange:BUTTON_DPAD_LEFT
                   keyCode:self.keyMapping.dpad_left_key
                wasPressed:(oldButtons & BUTTON_DPAD_LEFT)
                 isPressed:(buttons & BUTTON_DPAD_LEFT)];
  [self handleButtonChange:BUTTON_DPAD_RIGHT
                   keyCode:self.keyMapping.dpad_right_key
                wasPressed:(oldButtons & BUTTON_DPAD_RIGHT)
                 isPressed:(buttons & BUTTON_DPAD_RIGHT)];

  self.buttonState = buttons;

  // Handle left stick -> mouse movement
  float leftX = [self normalizeStickValue:lsX];
  float leftY = [self normalizeStickValue:lsY];

  if (fabs(leftX) <= self.leftStickDeadzone) {
    leftX = 0;
  }
  if (fabs(leftY) <= self.leftStickDeadzone) {
    leftY = 0;
  }
  [self setMouseStickX:leftX y:leftY];

  self.leftStickX = lsX;
  self.leftStickY = lsY;
  self.rightStickX = rsX;
  self.rightStickY = rsY;

  // Handle triggers -> mouse buttons
  // Left trigger = right click, Right trigger = left click
  BOOL ltPressed = lt > 127;
  BOOL rtPressed = rt > 127;
  BOOL wasLtPressed = self.leftTrigger > 127;
  BOOL wasRtPressed = self.rightTrigger > 127;

  if (ltPressed != wasLtPressed) {
    [self mouseButton:kCGMouseButtonRight pressed:ltPressed];
  }
  if (rtPressed != wasRtPressed) {
    [self mouseButton:kCGMouseButtonLeft pressed:rtPressed];
  }

  self.leftTrigger = lt;
  self.rightTrigger = rt;
}

@end
