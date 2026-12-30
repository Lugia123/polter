// Ghostty's internal embedder API, a.k.a. "libghostty-internal".
//
// The only consumer of this API is the macOS app, and while it is fairly
// comprehensive, it is tailored to the needs of the macOS app and not designed
// for external use, hence why most functions are undocumented and some are
// macOS-specific (e.g. ones dealing with the Metal graphics API).
// 
// External embedders should instead use `libghostty-vt` or other related
// packages, which are extensively documented and designed from the ground up
// to be used in other software. Header files for which can be found in
// `include/ghostty/`.
#ifndef GHOSTTY_H
#define GHOSTTY_H

#ifdef __cplusplus
extern "C" {
#endif

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef _MSC_VER
#include <BaseTsd.h>
typedef SSIZE_T ssize_t;
#else
#include <sys/types.h>
#endif

//-------------------------------------------------------------------
// Macros

#define GHOSTTY_SUCCESS 0

// Symbol visibility for shared library builds. On Windows, functions
// are exported from the DLL when building and imported when consuming.
// On other platforms with GCC/Clang, functions are marked with default
// visibility so they remain accessible when the library is built with
// -fvisibility=hidden. For static library builds, define GHOSTTY_STATIC
// before including this header to make this a no-op.
#ifndef GHOSTTY_API
#if defined(GHOSTTY_STATIC)
  #define GHOSTTY_API
#elif defined(_WIN32) || defined(_WIN64)
  #ifdef GHOSTTY_BUILD_SHARED
    #define GHOSTTY_API __declspec(dllexport)
  #else
    #define GHOSTTY_API __declspec(dllimport)
  #endif
#elif defined(__GNUC__) && __GNUC__ >= 4
  #define GHOSTTY_API __attribute__((visibility("default")))
#else
  #define GHOSTTY_API
#endif
#endif

//-------------------------------------------------------------------
// Types

// Opaque types
typedef void* ghostty_app_t;
typedef void* ghostty_config_t;
typedef void* ghostty_surface_t;
typedef void* ghostty_inspector_t;

// All the types below are fully defined and must be kept in sync with
// their Zig counterparts. Any changes to these types MUST have an associated
// Zig change.
typedef enum {
  GHOSTTY_PLATFORM_INVALID,
  GHOSTTY_PLATFORM_MACOS,
  GHOSTTY_PLATFORM_IOS,
  // New platforms MUST be added to the end of this enum. The values are
  // part of the ABI and existing values must never be renumbered.
  GHOSTTY_PLATFORM_WIN32,
} ghostty_platform_e;

typedef enum {
  GHOSTTY_CLIPBOARD_STANDARD,
  GHOSTTY_CLIPBOARD_SELECTION,
  GHOSTTY_CLIPBOARD_PRIMARY,
} ghostty_clipboard_e;

// One representation of clipboard contents. The data is binary-safe with
// an explicit length; it is not necessarily null-terminated.
typedef struct {
  const char *mime;
  const char *data;
  size_t len;
} ghostty_clipboard_content_s;

// The payload for completing a clipboard read request. See
// ghostty_surface_complete_clipboard_request.
typedef struct {
  const ghostty_clipboard_content_s *contents;
  size_t contents_len;
  const char *const *available;
  size_t available_len;
  bool confirmed;
  bool remember;
} ghostty_clipboard_complete_s;

// The payload of a clipboard read confirmation request: the would-be
// completion contents plus the information shown in the permission
// prompt. See ghostty_runtime_confirm_read_clipboard_cb.
typedef struct {
  const ghostty_clipboard_content_s *contents;
  size_t contents_len;
  const char *const *available;
  size_t available_len;
  const char *name;
  bool can_remember;
} ghostty_clipboard_confirm_s;

typedef enum {
  GHOSTTY_CLIPBOARD_REQUEST_PASTE,
  GHOSTTY_CLIPBOARD_REQUEST_OSC_52_READ,
  GHOSTTY_CLIPBOARD_REQUEST_OSC_52_WRITE,
  GHOSTTY_CLIPBOARD_REQUEST_KITTY_READ,
  GHOSTTY_CLIPBOARD_REQUEST_KITTY_WRITE,
  GHOSTTY_CLIPBOARD_REQUEST_LIST,
} ghostty_clipboard_request_e;

// apprt.ClipboardReadResult
typedef enum {
  GHOSTTY_CLIPBOARD_READ_STARTED,
  GHOSTTY_CLIPBOARD_READ_UNAVAILABLE,
  GHOSTTY_CLIPBOARD_READ_UNSUPPORTED,
} ghostty_clipboard_read_result_e;

typedef enum {
  GHOSTTY_MOUSE_RELEASE,
  GHOSTTY_MOUSE_PRESS,
} ghostty_input_mouse_state_e;

typedef enum {
  GHOSTTY_MOUSE_UNKNOWN,
  GHOSTTY_MOUSE_LEFT,
  GHOSTTY_MOUSE_RIGHT,
  GHOSTTY_MOUSE_MIDDLE,
  GHOSTTY_MOUSE_FOUR,
  GHOSTTY_MOUSE_FIVE,
  GHOSTTY_MOUSE_SIX,
  GHOSTTY_MOUSE_SEVEN,
  GHOSTTY_MOUSE_EIGHT,
  GHOSTTY_MOUSE_NINE,
  GHOSTTY_MOUSE_TEN,
  GHOSTTY_MOUSE_ELEVEN,
} ghostty_input_mouse_button_e;

typedef enum {
  GHOSTTY_MOUSE_MOMENTUM_NONE,
  GHOSTTY_MOUSE_MOMENTUM_BEGAN,
  GHOSTTY_MOUSE_MOMENTUM_STATIONARY,
  GHOSTTY_MOUSE_MOMENTUM_CHANGED,
  GHOSTTY_MOUSE_MOMENTUM_ENDED,
  GHOSTTY_MOUSE_MOMENTUM_CANCELLED,
  GHOSTTY_MOUSE_MOMENTUM_MAY_BEGIN,
} ghostty_input_mouse_momentum_e;

typedef enum {
  GHOSTTY_COLOR_SCHEME_LIGHT = 0,
  GHOSTTY_COLOR_SCHEME_DARK = 1,
} ghostty_color_scheme_e;

// This is a packed struct (see src/input/mouse.zig) but the C standard
// afaik doesn't let us reliably define packed structs so we build it up
// from scratch.
typedef int ghostty_input_scroll_mods_t;

typedef enum {
  GHOSTTY_MODS_NONE = 0,
  GHOSTTY_MODS_SHIFT = 1 << 0,
  GHOSTTY_MODS_CTRL = 1 << 1,
  GHOSTTY_MODS_ALT = 1 << 2,
  GHOSTTY_MODS_SUPER = 1 << 3,
  GHOSTTY_MODS_CAPS = 1 << 4,
  GHOSTTY_MODS_NUM = 1 << 5,
  GHOSTTY_MODS_SHIFT_RIGHT = 1 << 6,
  GHOSTTY_MODS_CTRL_RIGHT = 1 << 7,
  GHOSTTY_MODS_ALT_RIGHT = 1 << 8,
  GHOSTTY_MODS_SUPER_RIGHT = 1 << 9,
} ghostty_input_mods_e;

typedef enum {
  GHOSTTY_BINDING_FLAGS_CONSUMED = 1 << 0,
  GHOSTTY_BINDING_FLAGS_ALL = 1 << 1,
  GHOSTTY_BINDING_FLAGS_GLOBAL = 1 << 2,
  GHOSTTY_BINDING_FLAGS_PERFORMABLE = 1 << 3,
  // Performable but kept in the reverse map, so in menus anyway. Only the
  // macOS defaults set it (cmd+c/v/z, shift+cmd+z). See Binding.Flags.menu.
  GHOSTTY_BINDING_FLAGS_MENU = 1 << 4,
} ghostty_binding_flags_e;

typedef enum {
  GHOSTTY_ACTION_RELEASE,
  GHOSTTY_ACTION_PRESS,
  GHOSTTY_ACTION_REPEAT,
} ghostty_input_action_e;

// Based on: https://www.w3.org/TR/uievents-code/
typedef enum {
  GHOSTTY_KEY_UNIDENTIFIED,

  // "Writing System Keys" § 3.1.1
  GHOSTTY_KEY_BACKQUOTE,
  GHOSTTY_KEY_BACKSLASH,
  GHOSTTY_KEY_BRACKET_LEFT,
  GHOSTTY_KEY_BRACKET_RIGHT,
  GHOSTTY_KEY_COMMA,
  GHOSTTY_KEY_DIGIT_0,
  GHOSTTY_KEY_DIGIT_1,
  GHOSTTY_KEY_DIGIT_2,
  GHOSTTY_KEY_DIGIT_3,
  GHOSTTY_KEY_DIGIT_4,
  GHOSTTY_KEY_DIGIT_5,
  GHOSTTY_KEY_DIGIT_6,
  GHOSTTY_KEY_DIGIT_7,
  GHOSTTY_KEY_DIGIT_8,
  GHOSTTY_KEY_DIGIT_9,
  GHOSTTY_KEY_EQUAL,
  GHOSTTY_KEY_INTL_BACKSLASH,
  GHOSTTY_KEY_INTL_RO,
  GHOSTTY_KEY_INTL_YEN,
  GHOSTTY_KEY_A,
  GHOSTTY_KEY_B,
  GHOSTTY_KEY_C,
  GHOSTTY_KEY_D,
  GHOSTTY_KEY_E,
  GHOSTTY_KEY_F,
  GHOSTTY_KEY_G,
  GHOSTTY_KEY_H,
  GHOSTTY_KEY_I,
  GHOSTTY_KEY_J,
  GHOSTTY_KEY_K,
  GHOSTTY_KEY_L,
  GHOSTTY_KEY_M,
  GHOSTTY_KEY_N,
  GHOSTTY_KEY_O,
  GHOSTTY_KEY_P,
  GHOSTTY_KEY_Q,
  GHOSTTY_KEY_R,
  GHOSTTY_KEY_S,
  GHOSTTY_KEY_T,
  GHOSTTY_KEY_U,
  GHOSTTY_KEY_V,
  GHOSTTY_KEY_W,
  GHOSTTY_KEY_X,
  GHOSTTY_KEY_Y,
  GHOSTTY_KEY_Z,
  GHOSTTY_KEY_MINUS,
  GHOSTTY_KEY_PERIOD,
  GHOSTTY_KEY_QUOTE,
  GHOSTTY_KEY_SEMICOLON,
  GHOSTTY_KEY_SLASH,

  // "Functional Keys" § 3.1.2
  GHOSTTY_KEY_ALT_LEFT,
  GHOSTTY_KEY_ALT_RIGHT,
  GHOSTTY_KEY_BACKSPACE,
  GHOSTTY_KEY_CAPS_LOCK,
  GHOSTTY_KEY_CONTEXT_MENU,
  GHOSTTY_KEY_CONTROL_LEFT,
  GHOSTTY_KEY_CONTROL_RIGHT,
  GHOSTTY_KEY_ENTER,
  GHOSTTY_KEY_META_LEFT,
  GHOSTTY_KEY_META_RIGHT,
  GHOSTTY_KEY_SHIFT_LEFT,
  GHOSTTY_KEY_SHIFT_RIGHT,
  GHOSTTY_KEY_SPACE,
  GHOSTTY_KEY_TAB,
  GHOSTTY_KEY_CONVERT,
  GHOSTTY_KEY_KANA_MODE,
  GHOSTTY_KEY_NON_CONVERT,

  // "Control Pad Section" § 3.2
  GHOSTTY_KEY_DELETE,
  GHOSTTY_KEY_END,
  GHOSTTY_KEY_HELP,
  GHOSTTY_KEY_HOME,
  GHOSTTY_KEY_INSERT,
  GHOSTTY_KEY_PAGE_DOWN,
  GHOSTTY_KEY_PAGE_UP,

  // "Arrow Pad Section" § 3.3
  GHOSTTY_KEY_ARROW_DOWN,
  GHOSTTY_KEY_ARROW_LEFT,
  GHOSTTY_KEY_ARROW_RIGHT,
  GHOSTTY_KEY_ARROW_UP,

  // "Numpad Section" § 3.4
  GHOSTTY_KEY_NUM_LOCK,
  GHOSTTY_KEY_NUMPAD_0,
  GHOSTTY_KEY_NUMPAD_1,
  GHOSTTY_KEY_NUMPAD_2,
  GHOSTTY_KEY_NUMPAD_3,
  GHOSTTY_KEY_NUMPAD_4,
  GHOSTTY_KEY_NUMPAD_5,
  GHOSTTY_KEY_NUMPAD_6,
  GHOSTTY_KEY_NUMPAD_7,
  GHOSTTY_KEY_NUMPAD_8,
  GHOSTTY_KEY_NUMPAD_9,
  GHOSTTY_KEY_NUMPAD_ADD,
  GHOSTTY_KEY_NUMPAD_BACKSPACE,
  GHOSTTY_KEY_NUMPAD_CLEAR,
  GHOSTTY_KEY_NUMPAD_CLEAR_ENTRY,
  GHOSTTY_KEY_NUMPAD_COMMA,
  GHOSTTY_KEY_NUMPAD_DECIMAL,
  GHOSTTY_KEY_NUMPAD_DIVIDE,
  GHOSTTY_KEY_NUMPAD_ENTER,
  GHOSTTY_KEY_NUMPAD_EQUAL,
  GHOSTTY_KEY_NUMPAD_MEMORY_ADD,
  GHOSTTY_KEY_NUMPAD_MEMORY_CLEAR,
  GHOSTTY_KEY_NUMPAD_MEMORY_RECALL,
  GHOSTTY_KEY_NUMPAD_MEMORY_STORE,
  GHOSTTY_KEY_NUMPAD_MEMORY_SUBTRACT,
  GHOSTTY_KEY_NUMPAD_MULTIPLY,
  GHOSTTY_KEY_NUMPAD_PAREN_LEFT,
  GHOSTTY_KEY_NUMPAD_PAREN_RIGHT,
  GHOSTTY_KEY_NUMPAD_SUBTRACT,
  GHOSTTY_KEY_NUMPAD_SEPARATOR,
  GHOSTTY_KEY_NUMPAD_UP,
  GHOSTTY_KEY_NUMPAD_DOWN,
  GHOSTTY_KEY_NUMPAD_RIGHT,
  GHOSTTY_KEY_NUMPAD_LEFT,
  GHOSTTY_KEY_NUMPAD_BEGIN,
  GHOSTTY_KEY_NUMPAD_HOME,
  GHOSTTY_KEY_NUMPAD_END,
  GHOSTTY_KEY_NUMPAD_INSERT,
  GHOSTTY_KEY_NUMPAD_DELETE,
  GHOSTTY_KEY_NUMPAD_PAGE_UP,
  GHOSTTY_KEY_NUMPAD_PAGE_DOWN,

  // "Function Section" § 3.5
  GHOSTTY_KEY_ESCAPE,
  GHOSTTY_KEY_F1,
  GHOSTTY_KEY_F2,
  GHOSTTY_KEY_F3,
  GHOSTTY_KEY_F4,
  GHOSTTY_KEY_F5,
  GHOSTTY_KEY_F6,
  GHOSTTY_KEY_F7,
  GHOSTTY_KEY_F8,
  GHOSTTY_KEY_F9,
  GHOSTTY_KEY_F10,
  GHOSTTY_KEY_F11,
  GHOSTTY_KEY_F12,
  GHOSTTY_KEY_F13,
  GHOSTTY_KEY_F14,
  GHOSTTY_KEY_F15,
  GHOSTTY_KEY_F16,
  GHOSTTY_KEY_F17,
  GHOSTTY_KEY_F18,
  GHOSTTY_KEY_F19,
  GHOSTTY_KEY_F20,
  GHOSTTY_KEY_F21,
  GHOSTTY_KEY_F22,
  GHOSTTY_KEY_F23,
  GHOSTTY_KEY_F24,
  GHOSTTY_KEY_F25,
  GHOSTTY_KEY_FN,
  GHOSTTY_KEY_FN_LOCK,
  GHOSTTY_KEY_PRINT_SCREEN,
  GHOSTTY_KEY_SCROLL_LOCK,
  GHOSTTY_KEY_PAUSE,

  // "Media Keys" § 3.6
  GHOSTTY_KEY_BROWSER_BACK,
  GHOSTTY_KEY_BROWSER_FAVORITES,
  GHOSTTY_KEY_BROWSER_FORWARD,
  GHOSTTY_KEY_BROWSER_HOME,
  GHOSTTY_KEY_BROWSER_REFRESH,
  GHOSTTY_KEY_BROWSER_SEARCH,
  GHOSTTY_KEY_BROWSER_STOP,
  GHOSTTY_KEY_EJECT,
  GHOSTTY_KEY_LAUNCH_APP_1,
  GHOSTTY_KEY_LAUNCH_APP_2,
  GHOSTTY_KEY_LAUNCH_MAIL,
  GHOSTTY_KEY_MEDIA_PLAY_PAUSE,
  GHOSTTY_KEY_MEDIA_SELECT,
  GHOSTTY_KEY_MEDIA_STOP,
  GHOSTTY_KEY_MEDIA_TRACK_NEXT,
  GHOSTTY_KEY_MEDIA_TRACK_PREVIOUS,
  GHOSTTY_KEY_POWER,
  GHOSTTY_KEY_SLEEP,
  GHOSTTY_KEY_AUDIO_VOLUME_DOWN,
  GHOSTTY_KEY_AUDIO_VOLUME_MUTE,
  GHOSTTY_KEY_AUDIO_VOLUME_UP,
  GHOSTTY_KEY_WAKE_UP,

  // "Legacy, Non-standard, and Special Keys" § 3.7
  GHOSTTY_KEY_COPY,
  GHOSTTY_KEY_CUT,
  GHOSTTY_KEY_PASTE,
} ghostty_input_key_e;

typedef struct {
  ghostty_input_action_e action;
  ghostty_input_mods_e mods;
  ghostty_input_mods_e consumed_mods;
  uint32_t keycode;
  const char* text;
  uint32_t unshifted_codepoint;
  bool composing;
} ghostty_input_key_s;

typedef enum {
  GHOSTTY_TRIGGER_PHYSICAL,
  GHOSTTY_TRIGGER_UNICODE,
  GHOSTTY_TRIGGER_CATCH_ALL,
} ghostty_input_trigger_tag_e;

typedef union {
  ghostty_input_key_e physical;
  uint32_t unicode;
  // catch_all has no payload
} ghostty_input_trigger_key_u;

typedef struct {
  ghostty_input_trigger_tag_e tag;
  ghostty_input_trigger_key_u key;
  ghostty_input_mods_e mods;
} ghostty_input_trigger_s;

typedef struct {
  const char* action_key;
  const char* action;
  const char* title;
  const char* description;
} ghostty_command_s;

// One row of the keybind listing: either a binding, or an action that has no
// binding at all.
//
// **Why this is not ghostty_config_trigger.** That call answers "what key
// runs this action?" out of the reverse map, and the reverse map
// deliberately omits `performable` bindings so that GUI toolkits do not
// register them as menu accelerators. Correct for a menu, wrong for a
// listing: a page built on it shows exactly the blanks the menu shows. This
// listing reads the forward table. `ghostty_config_trigger` is unchanged and
// remains the right call for a menu.
//
// **NOT COVERED: the action's argument.** `goto_tab:3` and `goto_tab:7` are
// two bindings of one action, and this struct cannot tell them apart -- it
// carries the action's tag, not the parsed action. A page that groups by
// action does not need the difference. **A future "let the user rebind this"
// feature will need it, and adding it means extending a published C ABI,
// which is expensive.** It is left out deliberately rather than by oversight.
typedef struct {
  // The action's stable tag, e.g. "goto_tab". Static storage, never null, and
  // never freed by the caller: it points at a compile-time constant. That is
  // why this API allocates nothing and has no matching _free.
  const char* action;
  uintptr_t action_len;

  // True when this row is a real binding. False means "this action exists and
  // has no key today" -- the rows that let an action with no default binding,
  // such as toggle_secure_input, appear in a listing at all.
  bool bound;

  // Meaningful only when `bound`. A struct rather than a string on purpose:
  // macOS renders this as "⌘3" and Windows as "Ctrl+3", so the formatting
  // belongs to the host.
  ghostty_input_trigger_s trigger;

  // Bits of ghostty_binding_flags_e. PERFORMABLE without MENU is the pair a
  // listing cares about: it is why the binding is missing from the reverse
  // map, and so from the menu. PERFORMABLE with MENU is in the menu.
  uint8_t flags;

  // True when the binding is reached through a leader-key sequence, in which
  // case `trigger` is only its FIRST step.
  //
  // **Zero real data stands behind this field today.** The default
  // configuration contains no sequenced bindings -- that was measured, not
  // assumed -- so nothing in the tree exercises it. It is declared, not
  // verified.
  bool sequence;
} ghostty_keybind_s;

typedef enum {
  GHOSTTY_BUILD_MODE_DEBUG,
  GHOSTTY_BUILD_MODE_RELEASE_SAFE,
  GHOSTTY_BUILD_MODE_RELEASE_FAST,
  GHOSTTY_BUILD_MODE_RELEASE_SMALL,
} ghostty_build_mode_e;

typedef struct {
  ghostty_build_mode_e build_mode;
  const char* version;
  uintptr_t version_len;
} ghostty_info_s;

typedef struct {
  const char* message;
} ghostty_diagnostic_s;

typedef struct {
  const char* ptr;
  uintptr_t len;
  bool sentinel;
} ghostty_string_s;

typedef struct {
  double tl_px_x;
  double tl_px_y;
  uint32_t offset_start;
  uint32_t offset_len;
  const char* text;
  uintptr_t text_len;
} ghostty_text_s;

typedef enum {
  GHOSTTY_POINT_ACTIVE,
  GHOSTTY_POINT_VIEWPORT,
  GHOSTTY_POINT_SCREEN,
  GHOSTTY_POINT_SURFACE,
} ghostty_point_tag_e;

typedef enum {
  GHOSTTY_POINT_COORD_EXACT,
  GHOSTTY_POINT_COORD_TOP_LEFT,
  GHOSTTY_POINT_COORD_BOTTOM_RIGHT,
} ghostty_point_coord_e;

typedef struct {
  ghostty_point_tag_e tag;
  ghostty_point_coord_e coord;
  uint32_t x;
  uint32_t y;
} ghostty_point_s;

typedef struct {
  ghostty_point_s top_left;
  ghostty_point_s bottom_right;
  bool rectangle;
} ghostty_selection_s;

typedef struct {
  const char* key;
  const char* value;
} ghostty_env_var_s;

typedef struct {
  void* nsview;
} ghostty_platform_macos_s;

typedef struct {
  void* uiview;
} ghostty_platform_ios_s;

typedef struct {
  void* hwnd;
} ghostty_platform_win32_s;

typedef union {
  ghostty_platform_macos_s macos;
  ghostty_platform_ios_s ios;
  ghostty_platform_win32_s win32;
} ghostty_platform_u;

typedef enum {
  GHOSTTY_SURFACE_CONTEXT_WINDOW = 0,
  GHOSTTY_SURFACE_CONTEXT_TAB = 1,
  GHOSTTY_SURFACE_CONTEXT_SPLIT = 2,
} ghostty_surface_context_e;

typedef struct {
  ghostty_platform_e platform_tag;
  ghostty_platform_u platform;
  void* userdata;
  double scale_factor;
  float font_size;
  const char* working_directory;
  const char* command;
  ghostty_env_var_s* env_vars;
  size_t env_var_count;
  const char* initial_input;
  bool wait_after_command;
  ghostty_surface_context_e context;

  // True when this surface is being opened to run the chat interface, so
  // that requests from it count as the user rather than as a terminal.
  // Only the host may set this; see dev-docs/poltergeist/chatui.md.
  bool poltergeist_chat;

  // An opaque per-pane history handle from a saved project's pane
  // (Project.Leaf.history in Zig), or NULL if this surface is not being
  // restored from a project. The apprt does not interpret this string --
  // what it means (a HISTFILE-compatible filename, a fish session name)
  // depends on which shell core ends up spawning, which the apprt does
  // not know in advance. See apprt.embedded.Surface.Options.history_restore.
  const char* history_restore;

  // The absolute path of a scrollback snapshot saved with this pane by
  // ghostty_surface_capture_scrollback, or NULL if this surface is not being
  // restored from a project. Core reads it before the shell starts; a file
  // that is missing or cannot be decoded gives an empty terminal, and one
  // that cannot be decoded is deleted. See dev-docs/project-scrollback.md.
  const char* scrollback_restore;
  // The surface's size in pixels, exactly as the apprt will report it with
  // ghostty_surface_set_size, or 0 if it does not know yet (an 800x600
  // placeholder is used then, as it always was). The terminal is built at
  // this size and a scrollback_restore is restored into it, so a wrong size
  // here means the restored screen is resized again when the real one
  // arrives. See src/apprt/initial_size.zig.
  uint32_t width;
  uint32_t height;
} ghostty_surface_config_s;

typedef struct {
  uint16_t columns;
  uint16_t rows;
  uint32_t width_px;
  uint32_t height_px;
  uint32_t cell_width_px;
  uint32_t cell_height_px;
} ghostty_surface_size_s;

// Config types

// config.Path
typedef struct {
  const char* path;
  bool optional;
} ghostty_config_path_s;

// config.Color
typedef struct {
  uint8_t r;
  uint8_t g;
  uint8_t b;
} ghostty_config_color_s;

// config.ColorList
typedef struct {
  const ghostty_config_color_s* colors;
  size_t len;
} ghostty_config_color_list_s;

// config.RepeatableCommand
typedef struct {
  const ghostty_command_s* commands;
  size_t len;
} ghostty_config_command_list_s;

// config.Palette
typedef struct {
  ghostty_config_color_s colors[256];
} ghostty_config_palette_s;

// config.QuickTerminalSize
typedef enum {
  GHOSTTY_QUICK_TERMINAL_SIZE_NONE,
  GHOSTTY_QUICK_TERMINAL_SIZE_PERCENTAGE,
  GHOSTTY_QUICK_TERMINAL_SIZE_PIXELS,
} ghostty_quick_terminal_size_tag_e;

typedef union {
  float percentage;
  uint32_t pixels;
} ghostty_quick_terminal_size_value_u;

typedef struct {
  ghostty_quick_terminal_size_tag_e tag;
  ghostty_quick_terminal_size_value_u value;
} ghostty_quick_terminal_size_s;

typedef struct {
  ghostty_quick_terminal_size_s primary;
  ghostty_quick_terminal_size_s secondary;
} ghostty_config_quick_terminal_size_s;

// config.Fullscreen
typedef enum {
  GHOSTTY_CONFIG_FULLSCREEN_FALSE,
  GHOSTTY_CONFIG_FULLSCREEN_TRUE,
  GHOSTTY_CONFIG_FULLSCREEN_NON_NATIVE,
  GHOSTTY_CONFIG_FULLSCREEN_NON_NATIVE_VISIBLE_MENU,
  GHOSTTY_CONFIG_FULLSCREEN_NON_NATIVE_PADDED_NOTCH,
} ghostty_config_fullscreen_e;

// apprt.Target.Key
typedef enum {
  GHOSTTY_TARGET_APP,
  GHOSTTY_TARGET_SURFACE,
} ghostty_target_tag_e;

typedef union {
  ghostty_surface_t surface;
} ghostty_target_u;

typedef struct {
  ghostty_target_tag_e tag;
  ghostty_target_u target;
} ghostty_target_s;

// apprt.action.SplitDirection
typedef enum {
  GHOSTTY_SPLIT_DIRECTION_RIGHT,
  GHOSTTY_SPLIT_DIRECTION_DOWN,
  GHOSTTY_SPLIT_DIRECTION_LEFT,
  GHOSTTY_SPLIT_DIRECTION_UP,
} ghostty_action_split_direction_e;

// apprt.action.GotoSplit
typedef enum {
  GHOSTTY_GOTO_SPLIT_PREVIOUS,
  GHOSTTY_GOTO_SPLIT_NEXT,
  GHOSTTY_GOTO_SPLIT_UP,
  GHOSTTY_GOTO_SPLIT_LEFT,
  GHOSTTY_GOTO_SPLIT_DOWN,
  GHOSTTY_GOTO_SPLIT_RIGHT,
} ghostty_action_goto_split_e;

// apprt.action.PaneStack
typedef enum {
  GHOSTTY_PANE_STACK_NEW,
  GHOSTTY_PANE_STACK_NEXT,
  GHOSTTY_PANE_STACK_PREVIOUS,
  GHOSTTY_PANE_STACK_OUT,
  GHOSTTY_PANE_STACK_ONTO_NEXT,
  GHOSTTY_PANE_STACK_ONTO_PREVIOUS,
} ghostty_action_pane_stack_e;

// apprt.action.GotoWindow
typedef enum {
  GHOSTTY_GOTO_WINDOW_PREVIOUS,
  GHOSTTY_GOTO_WINDOW_NEXT,
} ghostty_action_goto_window_e;

// apprt.action.ResizeSplit.Direction
typedef enum {
  GHOSTTY_RESIZE_SPLIT_UP,
  GHOSTTY_RESIZE_SPLIT_DOWN,
  GHOSTTY_RESIZE_SPLIT_LEFT,
  GHOSTTY_RESIZE_SPLIT_RIGHT,
} ghostty_action_resize_split_direction_e;

// apprt.action.ResizeSplit
typedef struct {
  uint16_t amount;
  ghostty_action_resize_split_direction_e direction;
} ghostty_action_resize_split_s;

// apprt.action.MoveTab
typedef struct {
  ssize_t amount;
} ghostty_action_move_tab_s;

// apprt.action.GotoTab
typedef enum {
  GHOSTTY_GOTO_TAB_PREVIOUS = -1,
  GHOSTTY_GOTO_TAB_NEXT = -2,
  GHOSTTY_GOTO_TAB_LAST = -3,
} ghostty_action_goto_tab_e;

// apprt.action.Fullscreen
typedef enum {
  GHOSTTY_FULLSCREEN_NATIVE,
  GHOSTTY_FULLSCREEN_MACOS_NON_NATIVE,
  GHOSTTY_FULLSCREEN_MACOS_NON_NATIVE_VISIBLE_MENU,
  GHOSTTY_FULLSCREEN_MACOS_NON_NATIVE_PADDED_NOTCH,
} ghostty_action_fullscreen_e;

// apprt.action.FloatWindow
typedef enum {
  GHOSTTY_FLOAT_WINDOW_ON,
  GHOSTTY_FLOAT_WINDOW_OFF,
  GHOSTTY_FLOAT_WINDOW_TOGGLE,
} ghostty_action_float_window_e;

// apprt.action.SecureInput
typedef enum {
  GHOSTTY_SECURE_INPUT_ON,
  GHOSTTY_SECURE_INPUT_OFF,
  GHOSTTY_SECURE_INPUT_TOGGLE,
} ghostty_action_secure_input_e;

// apprt.action.Inspector
typedef enum {
  GHOSTTY_INSPECTOR_TOGGLE,
  GHOSTTY_INSPECTOR_SHOW,
  GHOSTTY_INSPECTOR_HIDE,
} ghostty_action_inspector_e;

// apprt.action.ExportTerminalIO.C
typedef struct {
  const char* contents;
  size_t len;
} ghostty_action_export_terminal_io_s;

// apprt.action.QuitTimer
typedef enum {
  GHOSTTY_QUIT_TIMER_START,
  GHOSTTY_QUIT_TIMER_STOP,
} ghostty_action_quit_timer_e;

// apprt.action.Readonly
typedef enum {
  GHOSTTY_READONLY_OFF,
  GHOSTTY_READONLY_ON,
} ghostty_action_readonly_e;

// apprt.action.DesktopNotification.C
typedef struct {
  const char* title;
  const char* body;
} ghostty_action_desktop_notification_s;

// apprt.action.SetTitle.C
//
// `is_explicit` is true when the title was chosen on purpose (a rename, or
// `set_surface_title`) rather than reported by the running program; an
// apprt that remembers an explicit title protects it from being
// overwritten by the next thing the program says.
//
// Named `is_explicit` rather than `explicit`: the latter is a C++ keyword,
// and this header is parsed by more than one C++ translation unit.
typedef struct {
  const char* title;
  bool is_explicit;
} ghostty_action_set_title_s;

// apprt.action.PoltergeistMark.Role
typedef enum {
  GHOSTTY_POLTERGEIST_ROLE_NONE,
  GHOSTTY_POLTERGEIST_ROLE_SUPERVISOR,
  GHOSTTY_POLTERGEIST_ROLE_WATCHED,
} ghostty_action_poltergeist_role_e;

// apprt.action.PoltergeistMark.HostClass
//
// How the agent CLI in this terminal takes a change of persona. UNKNOWN is
// zero because zero is the honest answer: no agent has connected, or its
// clientInfo.name is not one that has been measured. It is a fourth state,
// not a flavour of the other three -- drawn as HOT, "not yet in effect"
// looks like "already in effect"; drawn as COLD, a Claude Code user
// restarts for nothing.
typedef enum {
  GHOSTTY_POLTERGEIST_HOST_UNKNOWN = 0,
  GHOSTTY_POLTERGEIST_HOST_HOT,
  GHOSTTY_POLTERGEIST_HOST_WARM,
  GHOSTTY_POLTERGEIST_HOST_COLD,
} ghostty_action_poltergeist_host_class_e;

// One row of ghostty_app_personas: a key to name in an action string, and a
// name to show. Both belong to the core; copy them.
typedef struct {
  const char* key;
  const char* name;
} ghostty_persona_s;

// apprt.action.PoltergeistMark.Persona
//
// Which persona this terminal is wearing. Reached through a pointer on the
// mark below so that adding it does not widen ghostty_action_u -- see the
// comment there.
typedef struct {
  // The chosen preset's key, or NULL if the user never chose one.
  //
  // NULL means that and ONLY that. "No agent is connected" is the separate
  // field below, because merging them leaves a tab whose agent is still
  // connecting able to show only "No Role" -- telling the user their choice
  // is gone, so they make it again.
  const char* key;
  // Display name. NULL exactly when `key` is.
  const char* name;
  // The effective set has been moved away from what the persona declared.
  bool deviated;
  // Whether an agent is connected to Polter in this terminal. The persona is
  // kept either way; a tab may only be shown as *wearing* one while somebody
  // is in there to wear it.
  bool agent_present;
  ghostty_action_poltergeist_host_class_e host_class;
} ghostty_poltergeist_persona_s;

// apprt.action.PoltergeistPane.Color -- the order is Bus.PaneColor's and the
// Windows host's palette index; never renumbered.
typedef enum {
  GHOSTTY_POLTERGEIST_PANE_COLOR_NONE,
  GHOSTTY_POLTERGEIST_PANE_COLOR_BLUE,
  GHOSTTY_POLTERGEIST_PANE_COLOR_PURPLE,
  GHOSTTY_POLTERGEIST_PANE_COLOR_PINK,
  GHOSTTY_POLTERGEIST_PANE_COLOR_RED,
  GHOSTTY_POLTERGEIST_PANE_COLOR_ORANGE,
  GHOSTTY_POLTERGEIST_PANE_COLOR_YELLOW,
  GHOSTTY_POLTERGEIST_PANE_COLOR_GREEN,
  GHOSTTY_POLTERGEIST_PANE_COLOR_TEAL,
  GHOSTTY_POLTERGEIST_PANE_COLOR_GRAPHITE,
} ghostty_poltergeist_pane_color_e;

// apprt.action.PoltergeistPane.Workers
typedef enum {
  GHOSTTY_POLTERGEIST_WORKERS_ALLOWED,
  GHOSTTY_POLTERGEIST_WORKERS_REFUSED,
} ghostty_poltergeist_workers_e;

// apprt.action.PoltergeistPane.Flag: the supervisor's flag among a tab's
// dots -- raised (at its post) or lowered (silent past the threshold).
typedef enum {
  GHOSTTY_POLTERGEIST_FLAG_NONE,
  GHOSTTY_POLTERGEIST_FLAG_RAISED,
  GHOSTTY_POLTERGEIST_FLAG_LOWERED,
} ghostty_poltergeist_flag_e;

// apprt.action.PoltergeistPane (task 1699): the pane half of a surface's
// mark. Sent when the surface starts and whenever a field changes. `color`
// is the colour the user set, not the one shown: a supervisor with none
// set is drawn purple, decided by the host. Twelve bytes at 0, 4, 8.
typedef struct {
  ghostty_poltergeist_pane_color_e color;
  ghostty_poltergeist_workers_e workers;
  ghostty_poltergeist_flag_e flag;
} ghostty_action_poltergeist_pane_s;

// apprt.action.PoltergeistMark.C
typedef struct {
  const char* prefix;
  ghostty_action_poltergeist_role_e role;
  bool shielded;
  // The user is holding this terminal to its work. Sent as its own field
  // because it is not derivable out here: a terminal with no role carries no
  // prefix whether it is held or not.
  bool held;
  // The user has allowed a supervisor to answer this terminal's permission
  // prompts. Its own field for the same reason `held` is, and it deliberately
  // has no glyph in `prefix`: the other three are promises made to the person
  // at the terminal, this is a permission they granted to somebody else, and
  // it is shown in the menu it was granted from.
  bool may_authorise;
  // This supervisor lets the workers it minds name each other in a group post
  // and be typed into directly, instead of having those mentions redirected to
  // it. False on anything that is not a supervisor. Offset 15: it occupies
  // what was padding, so the struct is still 24 bytes and `persona` is still
  // at 16 -- a host that predates it reads every other field where it did.
  bool worker_mentions;
  // Never NULL. The core always has something to say -- if only "no persona
  // chosen, nobody connected" -- so every distinction lives in the fields
  // rather than in a second nearly-synonymous NULL.
  //
  // A pointer rather than four more fields: laid out flat this struct goes
  // from 16 bytes to 40, which sizes ghostty_action_u up from 24 and
  // ghostty_action_s from 32 to 48 -- moving *every other action's* payload
  // offset. The Windows host reads those offsets by hand out of a fixed
  // byte array, and its compile-time size assertion protects a rebuild but
  // not an old polter-host.exe loaded against a new ghostty-internal.dll.
  // Valid for the duration of the callback and no longer, the same rule
  // `prefix` follows.
  const ghostty_poltergeist_persona_s* persona;
} ghostty_action_poltergeist_mark_s;

// apprt.action.PromptTitle
typedef enum {
  GHOSTTY_PROMPT_TITLE_SURFACE,
  GHOSTTY_PROMPT_TITLE_TAB,
  GHOSTTY_PROMPT_TITLE_WINDOW,
} ghostty_action_prompt_title_e;

// apprt.action.Pwd.C
typedef struct {
  const char* pwd;
} ghostty_action_pwd_s;

// apprt.action.NewTab.Result
//
// UNANSWERED is zero on purpose: a cell the apprt did not write says the
// apprt said nothing, and the caller goes by the action's return value.
typedef enum {
  GHOSTTY_ACTION_NEW_TAB_RESULT_UNANSWERED,
  GHOSTTY_ACTION_NEW_TAB_RESULT_WILL_OPEN,
  GHOSTTY_ACTION_NEW_TAB_RESULT_REFUSED,
} ghostty_action_new_tab_result_e;

// Who wants the tab (task 1823). CORE opens in the background on both hosts:
// the tab in front stays in front, the window is not raised and the keyboard
// stays where it was. PERSON (a key, the menu, "+", the control room's
// "Start") is brought forward as ever. Zero is PERSON, what an older core
// that never wrote the field meant.
typedef enum {
  GHOSTTY_ACTION_NEW_TAB_BY_PERSON,
  GHOSTTY_ACTION_NEW_TAB_BY_CORE,
} ghostty_action_new_tab_by_e;

// Where a new tab should start. Empty means "wherever it would have
// started anyway", which is what a keybinding or a menu item passes.
//
// `result` is NULL when nobody needs an answer (a key, a menu item). When it
// is not, somebody is waiting to hear whether a terminal will be opened: an
// apprt that will not open one writes REFUSED rather than telling the person
// in a dialog nobody asked for.
typedef struct {
  const char* working_directory;
  ghostty_action_new_tab_result_e* result;
  ghostty_action_new_tab_by_e by;
} ghostty_action_new_tab_s;

// macOS only. An opaque plan for synchronous main-thread consumption.
// A host that cannot create the requested tab must refuse the action.
typedef struct {
  uint64_t plan_id;
} ghostty_action_poltergeist_new_managed_tab_s;

// Synchronous main-thread finalization. The action target is the precise
// new surface. A refused commit leaves it pending for rollback. The host
// owns the handle returned by ghostty_surface_new_managed_cli.
typedef struct {
  uint64_t plan_id;
  bool commit;
} ghostty_action_poltergeist_finish_managed_tab_s;

// apprt.action.OpenConfig
typedef enum {
  // Open the config in the OS default editor.
  GHOSTTY_ACTION_OPEN_CONFIG_OS_OPEN,
  // Open the config in a new window using $EDITOR or $VISUAL
  GHOSTTY_ACTION_OPEN_CONFIG_NEW_WINDOW,
} ghostty_action_open_config_e;

// terminal.MouseShape
typedef enum {
  GHOSTTY_MOUSE_SHAPE_DEFAULT,
  GHOSTTY_MOUSE_SHAPE_CONTEXT_MENU,
  GHOSTTY_MOUSE_SHAPE_HELP,
  GHOSTTY_MOUSE_SHAPE_POINTER,
  GHOSTTY_MOUSE_SHAPE_PROGRESS,
  GHOSTTY_MOUSE_SHAPE_WAIT,
  GHOSTTY_MOUSE_SHAPE_CELL,
  GHOSTTY_MOUSE_SHAPE_CROSSHAIR,
  GHOSTTY_MOUSE_SHAPE_TEXT,
  GHOSTTY_MOUSE_SHAPE_VERTICAL_TEXT,
  GHOSTTY_MOUSE_SHAPE_ALIAS,
  GHOSTTY_MOUSE_SHAPE_COPY,
  GHOSTTY_MOUSE_SHAPE_MOVE,
  GHOSTTY_MOUSE_SHAPE_NO_DROP,
  GHOSTTY_MOUSE_SHAPE_NOT_ALLOWED,
  GHOSTTY_MOUSE_SHAPE_GRAB,
  GHOSTTY_MOUSE_SHAPE_GRABBING,
  GHOSTTY_MOUSE_SHAPE_ALL_SCROLL,
  GHOSTTY_MOUSE_SHAPE_COL_RESIZE,
  GHOSTTY_MOUSE_SHAPE_ROW_RESIZE,
  GHOSTTY_MOUSE_SHAPE_N_RESIZE,
  GHOSTTY_MOUSE_SHAPE_E_RESIZE,
  GHOSTTY_MOUSE_SHAPE_S_RESIZE,
  GHOSTTY_MOUSE_SHAPE_W_RESIZE,
  GHOSTTY_MOUSE_SHAPE_NE_RESIZE,
  GHOSTTY_MOUSE_SHAPE_NW_RESIZE,
  GHOSTTY_MOUSE_SHAPE_SE_RESIZE,
  GHOSTTY_MOUSE_SHAPE_SW_RESIZE,
  GHOSTTY_MOUSE_SHAPE_EW_RESIZE,
  GHOSTTY_MOUSE_SHAPE_NS_RESIZE,
  GHOSTTY_MOUSE_SHAPE_NESW_RESIZE,
  GHOSTTY_MOUSE_SHAPE_NWSE_RESIZE,
  GHOSTTY_MOUSE_SHAPE_ZOOM_IN,
  GHOSTTY_MOUSE_SHAPE_ZOOM_OUT,
} ghostty_action_mouse_shape_e;

// apprt.action.MouseVisibility
typedef enum {
  GHOSTTY_MOUSE_VISIBLE,
  GHOSTTY_MOUSE_HIDDEN,
} ghostty_action_mouse_visibility_e;

// apprt.action.MouseOverLink
typedef struct {
  const char* url;
  size_t len;
} ghostty_action_mouse_over_link_s;

// apprt.action.SizeLimit
typedef struct {
  uint32_t min_width;
  uint32_t min_height;
  uint32_t max_width;
  uint32_t max_height;
} ghostty_action_size_limit_s;

// apprt.action.InitialSize
typedef struct {
  uint32_t width;
  uint32_t height;
} ghostty_action_initial_size_s;

// apprt.action.CellSize
typedef struct {
  uint32_t width;
  uint32_t height;
} ghostty_action_cell_size_s;

// renderer.Health
typedef enum {
  GHOSTTY_RENDERER_HEALTH_HEALTHY,
  GHOSTTY_RENDERER_HEALTH_UNHEALTHY,
} ghostty_action_renderer_health_e;

// apprt.action.KeySequence
typedef struct {
  bool active;
  ghostty_input_trigger_s trigger;
} ghostty_action_key_sequence_s;

// apprt.action.KeyTable.Tag
typedef enum {
  GHOSTTY_KEY_TABLE_ACTIVATE,
  GHOSTTY_KEY_TABLE_DEACTIVATE,
  GHOSTTY_KEY_TABLE_DEACTIVATE_ALL,
} ghostty_action_key_table_tag_e;

// apprt.action.KeyTable.CValue
typedef union {
  struct {
    const char *name;
    size_t len;
  } activate;
} ghostty_action_key_table_u;

// apprt.action.KeyTable.C
typedef struct {
  ghostty_action_key_table_tag_e tag;
  ghostty_action_key_table_u value;
} ghostty_action_key_table_s;

// apprt.action.ColorKind
typedef enum {
  GHOSTTY_ACTION_COLOR_KIND_FOREGROUND = -1,
  GHOSTTY_ACTION_COLOR_KIND_BACKGROUND = -2,
  GHOSTTY_ACTION_COLOR_KIND_CURSOR = -3,
} ghostty_action_color_kind_e;

// apprt.action.ColorChange
typedef struct {
  ghostty_action_color_kind_e kind;
  uint8_t r;
  uint8_t g;
  uint8_t b;
} ghostty_action_color_change_s;

// apprt.action.ConfigChange
typedef struct {
  ghostty_config_t config;
} ghostty_action_config_change_s;

// apprt.action.ReloadConfig
typedef struct {
  bool soft;
} ghostty_action_reload_config_s;

// apprt.action.OpenUrlKind
typedef enum {
  GHOSTTY_ACTION_OPEN_URL_KIND_UNKNOWN,
  GHOSTTY_ACTION_OPEN_URL_KIND_TEXT,
  GHOSTTY_ACTION_OPEN_URL_KIND_HTML,
  GHOSTTY_ACTION_OPEN_URL_KIND_OSC8,
} ghostty_action_open_url_kind_e;

// apprt.action.OpenUrl.C
typedef struct {
  ghostty_action_open_url_kind_e kind;
  const char* url;
  uintptr_t len;
} ghostty_action_open_url_s;

// apprt.action.CloseTabMode
typedef enum {
  GHOSTTY_ACTION_CLOSE_TAB_MODE_THIS,
  GHOSTTY_ACTION_CLOSE_TAB_MODE_OTHER,
  GHOSTTY_ACTION_CLOSE_TAB_MODE_RIGHT,
} ghostty_action_close_tab_mode_e;

// apprt.surface.Message.ChildExited
typedef struct {
  uint32_t exit_code;
  uint64_t timetime_ms;
} ghostty_surface_message_childexited_s;

// terminal.osc.Command.ProgressReport.State
typedef enum {
  GHOSTTY_PROGRESS_STATE_REMOVE,
  GHOSTTY_PROGRESS_STATE_SET,
  GHOSTTY_PROGRESS_STATE_ERROR,
  GHOSTTY_PROGRESS_STATE_INDETERMINATE,
  GHOSTTY_PROGRESS_STATE_PAUSE,
} ghostty_action_progress_report_state_e;

// terminal.osc.Command.ProgressReport.C
typedef struct {
  ghostty_action_progress_report_state_e state;
  // -1 if no progress was reported, otherwise 0-100 indicating percent
  // completeness.
  int8_t progress;
} ghostty_action_progress_report_s;

// apprt.action.CommandFinished.C
typedef struct {
  // -1 if no exit code was reported, otherwise 0-255
  int16_t exit_code;
  // number of nanoseconds that command was running for
  uint64_t duration;
} ghostty_action_command_finished_s;

// apprt.action.StartSearch.C
typedef struct {
  const char* needle;
} ghostty_action_start_search_s;

// apprt.action.SearchTotal
typedef struct {
  ssize_t total;
} ghostty_action_search_total_s;

// apprt.action.SearchSelected
typedef struct {
  ssize_t selected;
} ghostty_action_search_selected_s;

// terminal.Scrollbar
typedef struct {
  uint64_t total;
  uint64_t offset;
  uint64_t len;
} ghostty_action_scrollbar_s;

// apprt.action.PoltergeistClose.Scope
typedef enum {
  GHOSTTY_ACTION_POLTERGEIST_CLOSE_SCOPE_THIS_TAB,
  GHOSTTY_ACTION_POLTERGEIST_CLOSE_SCOPE_OTHER_TABS,
  GHOSTTY_ACTION_POLTERGEIST_CLOSE_SCOPE_TABS_TO_THE_RIGHT,
  GHOSTTY_ACTION_POLTERGEIST_CLOSE_SCOPE_WINDOW,
} ghostty_action_poltergeist_close_scope_e;

// apprt.action.PoltergeistClose.Result
typedef enum {
  GHOSTTY_ACTION_POLTERGEIST_CLOSE_RESULT_UNSUPPORTED,
  GHOSTTY_ACTION_POLTERGEIST_CLOSE_RESULT_CLOSED,
  GHOSTTY_ACTION_POLTERGEIST_CLOSE_RESULT_REFUSED,
} ghostty_action_poltergeist_close_result_e;

// apprt.action.PoltergeistClose
//
// `result` is an out parameter: the app writes the outcome through it
// before returning from the action callback, and the pointer is only valid
// for that call. An app that handles this action must write it.
typedef struct {
  ghostty_action_poltergeist_close_scope_e scope;
  bool confirm;
  ghostty_action_poltergeist_close_result_e* result;
} ghostty_action_poltergeist_close_s;

// apprt.action.NewSplit.Result
//
// UNSUPPORTED is first so that zero is the honest answer: an apprt that
// writes nothing is reported as not having split, rather than inheriting
// WILL_SPLIT by accident.
//
// WILL_SPLIT was called SPLIT until 2026-09-09, and the rename is the whole
// of the fix: an apprt may queue the work and answer before it runs, so
// "a split was made" is a tense this cell cannot promise.
typedef enum {
  GHOSTTY_ACTION_NEW_SPLIT_RESULT_UNSUPPORTED,
  GHOSTTY_ACTION_NEW_SPLIT_RESULT_WILL_SPLIT,
} ghostty_action_new_split_result_e;

// apprt.action.PoltergeistLayout.Result
//
// UNSUPPORTED is first for the reason it is first above: an apprt that writes
// nothing is reported as not having done it. It is also a first-class answer
// here rather than a fallback -- an apprt that does not rearrange panes says
// so, and the tool passes that on instead of claiming a layout was set.
typedef enum {
  GHOSTTY_ACTION_POLTERGEIST_LAYOUT_UNSUPPORTED,
  GHOSTTY_ACTION_POLTERGEIST_LAYOUT_APPLIED,
  GHOSTTY_ACTION_POLTERGEIST_LAYOUT_REFUSED,
} ghostty_action_poltergeist_layout_result_e;

// apprt.action.PoltergeistLayout.Out
//
// The buffer belongs to the caller. `len` is what the apprt wrote; `cap` is
// how much room there was.
typedef struct {
  ghostty_action_poltergeist_layout_result_e result;
  char* buf;
  size_t cap;
  size_t len;
} ghostty_action_poltergeist_layout_out_s;

// apprt.action.PoltergeistLayout
//
// `spec` is the shape asked for, as JSON. It is a string because the tree
// belongs to the apprt: the core does not know which surfaces share a tab, so
// a structure marshalled here would be a second model of something this side
// does not own.
typedef struct {
  const char* spec;
  ghostty_action_poltergeist_layout_out_s* out;
} ghostty_action_poltergeist_layout_s;

// apprt.action.PolterTabMove
//
// Move the target's tab to `index` in its strip, or in the strip of the
// window holding the surface whose handle is `window` (0: its own). A move:
// every terminal keeps its surface. The answer goes in `out` as for a
// layout; a refusal whose code is not "Refused" is {"code","message"}.
typedef struct {
  uint32_t index;
  uint64_t window;
  ghostty_action_poltergeist_layout_out_s* out;
} ghostty_action_polter_tab_move_s;

// apprt.action.PolterHighlight
//
// Light up the target surface for `terminal_highlight` (task 1689): bring it
// forward and make its pane stand out for `seconds` (5..120), or end its
// highlight now (0). `label` is NULL or one line of UTF-8, at most 40 code
// points, valid for the call. Answered before the call returns, in `out` as
// for a layout: applied with
// {"switched":{"window","tab","stack"},"front","timer","replaced"} (or
// {"ended":bool} for 0), refused with {"code","message"}.
typedef struct {
  uint32_t seconds;
  const char* label;
  ghostty_action_poltergeist_layout_out_s* out;
} ghostty_action_polter_highlight_s;

// apprt.action.ControlRoomChanged
//
// The control room's snapshot changed: fetch it with
// ghostty_app_control_snapshot. Sent when something changed and at no other
// time, at most four times a second -- there is nothing to poll for. `rev`
// is the snapshot's own `rev`.
typedef struct {
  uint64_t rev;
} ghostty_action_control_room_changed_s;

// apprt.action.ControlRoomAlert
//
// Call the person: somebody in a group has waited two minutes for them and
// they are not looking (src/poltergeist/ControlNotify.zig). Raise the system
// notification, with a sound, in the host's own words for `kind`; clicking it
// goes to the control room with `group` selected. Whether, when and how
// often are already decided. Everything is valid during the call only.
typedef enum {
  GHOSTTY_CONTROL_ROOM_ALERT_NEEDS_APPROVAL,
  GHOSTTY_CONTROL_ROOM_ALERT_NEEDS_ANSWER,
  GHOSTTY_CONTROL_ROOM_ALERT_FAILED,
} ghostty_control_room_alert_kind_e;

typedef struct {
  ghostty_control_room_alert_kind_e kind;
  // The group to name, and to select when the notification is clicked.
  const char* group;
  // How many more of the same supervisor's groups wait.
  uint32_t more;
  // The worker that waits, by name; empty when it is the supervisor.
  const char* who;
  // What it waits on, in its own words; may be empty.
  const char* text;
} ghostty_control_room_alert_s;

// One pointer: the action union is held to 24 bytes.
typedef struct {
  const ghostty_control_room_alert_s* alert;
} ghostty_action_control_room_alert_s;

// apprt.action.HistoryFilename
//
// Fired once, synchronously, when the surface is created (not on a
// recurring basis the way GHOSTTY_ACTION_PWD is -- this value is fixed at
// spawn). `filename` is the same opaque string the apprt should later
// store as Project.Leaf.history if the user saves this pane into a
// project. See src/CommandHistory.zig and src/Project.zig.
typedef struct {
  const char* filename;
} ghostty_action_history_filename_s;

// apprt.action.NewSplit
//
// An apprt that cannot start a split in `working_directory` must leave
// `result` alone and not split: splitting anyway, in the parent's directory,
// tells the caller it got what it asked for when it did not. `result` may be
// NULL when nobody needs an answer, and `working_directory` may be empty,
// which means "wherever the split source is standing".
typedef struct {
  ghostty_action_split_direction_e direction;
  const char* working_directory;
  ghostty_action_new_split_result_e* result;
} ghostty_action_new_split_s;

// apprt.action.PoltergeistNewStacked.Result (task 1797)
//
// UNSUPPORTED is first for the reason it is first above. WILL_STACK says the
// request was taken on, not that the terminal is there yet.
typedef enum {
  GHOSTTY_ACTION_POLTERGEIST_NEW_STACKED_RESULT_UNSUPPORTED,
  GHOSTTY_ACTION_POLTERGEIST_NEW_STACKED_RESULT_WILL_STACK,
} ghostty_action_poltergeist_new_stacked_result_e;

// apprt.action.PoltergeistNewStacked (task 1797)
//
// Open a new terminal in the target surface's pane, in front of it; the pane
// becomes a stack if it was not one. The new terminal is what the stack
// shows; keyboard focus stays where it was (both hosts alike). The same contract as new_split: an apprt
// that cannot start it in `working_directory` must leave `result` alone and
// open nothing. `working_directory` may be empty ("where the joined terminal
// is standing"); `result` may be NULL.
typedef struct {
  const char* working_directory;
  ghostty_action_poltergeist_new_stacked_result_e* result;
} ghostty_action_poltergeist_new_stacked_s;

// apprt.action.PoltergeistMovePane.As (task 1797)
typedef enum {
  GHOSTTY_POLTERGEIST_MOVE_PANE_STACK,
  GHOSTTY_POLTERGEIST_MOVE_PANE_SPLIT_RIGHT,
} ghostty_poltergeist_move_pane_as_e;

// apprt.action.PoltergeistMovePane (task 1797)
//
// Move the target surface's terminal to the one whose surface handle is
// `onto`: onto its stack (behind, at the end) or into a pane of its own split
// off it to the right. A move, across tabs and windows: the terminal keeps
// its surface and its process; the pane and the tab it leaves close when
// empty. The keyboard stays where it was. The answer goes in `out` as for a
// layout (`applied`, or `refused` with the reason as text).
typedef struct {
  uint64_t onto;
  ghostty_poltergeist_move_pane_as_e as;
  ghostty_action_poltergeist_layout_out_s* out;
} ghostty_action_poltergeist_move_pane_s;

// apprt.action.PoltergeistScreenshot.Result
//
// UNSUPPORTED is first for the reason it is first above. PENDING means the
// apprt kept `token` and will answer through
// ghostty_app_poltergeist_screenshot_complete.
typedef enum {
  GHOSTTY_ACTION_POLTERGEIST_SCREENSHOT_UNSUPPORTED,
  GHOSTTY_ACTION_POLTERGEIST_SCREENSHOT_DONE,
  GHOSTTY_ACTION_POLTERGEIST_SCREENSHOT_REFUSED,
  GHOSTTY_ACTION_POLTERGEIST_SCREENSHOT_PENDING,
} ghostty_action_poltergeist_screenshot_result_e;

// apprt.action.PoltergeistScreenshot.Out
//
// The buffer and the token belong to the caller. `len` is what the apprt
// wrote; `cap` is how much room there was. DONE leaves the result's JSON in
// the buffer, REFUSED leaves {"code","message"}, PENDING leaves nothing.
typedef struct {
  ghostty_action_poltergeist_screenshot_result_e result;
  uint64_t token;
  char* buf;
  size_t cap;
  size_t len;
} ghostty_action_poltergeist_screenshot_out_s;

// apprt.action.PoltergeistScreenshot
//
// `spec` is the request as JSON, valid for the call. The contract is
// dev-docs/poltergeist/screenshot.md, section 10.1.
typedef struct {
  const char* spec;
  ghostty_action_poltergeist_screenshot_out_s* out;
} ghostty_action_poltergeist_screenshot_s;

// apprt.action.PoltergeistTabPanes
//
// How many terminals share a tab with the target surface. The apprt writes
// `count` before it returns and never reads it.
//
// Zero is the honest default and the core reads it as "this apprt did not
// answer": a tab holding the target holds at least that one terminal, so no
// truthful answer is ever zero. An apprt that does not implement this action
// -- or writes nothing -- is therefore reported as not knowing, rather than
// as knowing that a tab is empty. Same reasoning as
// GHOSTTY_ACTION_POLTERGEIST_CLOSE_RESULT_UNSUPPORTED being first.
typedef struct {
  uint32_t* count;
} ghostty_action_poltergeist_tab_panes_s;

// Which window and which tab a surface is in, as two opaque keys. The
// caller's question is "are these two terminals in the same place", and
// equality answers it -- so no list crosses this boundary and no second id
// namespace is invented. The keys are not handles: nothing may be looked up
// by them and they do not survive a restart.
//
// Zero is the honest default and the core reads it as "this apprt did not
// answer", same as the count above: a surface that is on screen is in some
// window and some tab, so no truthful answer is ever zero. GTK does not
// implement this, so on Linux both stay zero and the tool reports null --
// which must keep meaning "nobody said", never "they are not together".
// apprt.action.PoltergeistGrouping.TabInfo
//
// Where the tab stands in its strip (from 0) and its title, into the
// caller's buffer. `index` starts at UINT32_MAX, "nobody said"; an apprt
// that does not fill this leaves it there.
typedef struct {
  uint32_t index;
  char* title;
  size_t cap;
  size_t len;
} ghostty_action_polter_tab_info_s;

typedef struct {
  uint64_t* window;
  uint64_t* tab;
  // Null unless the caller asks for the tab's place and title.
  ghostty_action_polter_tab_info_s* info;
} ghostty_action_poltergeist_grouping_s;

// apprt.Action.Key
typedef enum {
  GHOSTTY_ACTION_QUIT,
  GHOSTTY_ACTION_NEW_WINDOW,
  GHOSTTY_ACTION_NEW_TAB,
  GHOSTTY_ACTION_CLOSE_TAB,
  GHOSTTY_ACTION_NEW_SPLIT,
  GHOSTTY_ACTION_CLOSE_ALL_WINDOWS,
  GHOSTTY_ACTION_TOGGLE_MAXIMIZE,
  GHOSTTY_ACTION_TOGGLE_FULLSCREEN,
  GHOSTTY_ACTION_TOGGLE_TAB_OVERVIEW,
  GHOSTTY_ACTION_TOGGLE_WINDOW_DECORATIONS,
  GHOSTTY_ACTION_TOGGLE_QUICK_TERMINAL,
  GHOSTTY_ACTION_TOGGLE_COMMAND_PALETTE,
  GHOSTTY_ACTION_TOGGLE_VISIBILITY,
  GHOSTTY_ACTION_TOGGLE_BACKGROUND_OPACITY,
  GHOSTTY_ACTION_MOVE_TAB,
  GHOSTTY_ACTION_GOTO_TAB,
  GHOSTTY_ACTION_GOTO_SPLIT,
  GHOSTTY_ACTION_GOTO_WINDOW,
  GHOSTTY_ACTION_RESIZE_SPLIT,
  GHOSTTY_ACTION_EQUALIZE_SPLITS,
  GHOSTTY_ACTION_TOGGLE_SPLIT_ZOOM,
  GHOSTTY_ACTION_PRESENT_TERMINAL,
  GHOSTTY_ACTION_SIZE_LIMIT,
  GHOSTTY_ACTION_RESET_WINDOW_SIZE,
  GHOSTTY_ACTION_INITIAL_SIZE,
  GHOSTTY_ACTION_CELL_SIZE,
  GHOSTTY_ACTION_SCROLLBAR,
  GHOSTTY_ACTION_RENDER,
  GHOSTTY_ACTION_INSPECTOR,
  GHOSTTY_ACTION_SHOW_GTK_INSPECTOR,
  GHOSTTY_ACTION_RENDER_INSPECTOR,
  GHOSTTY_ACTION_EXPORT_TERMINAL_IO,
  GHOSTTY_ACTION_DESKTOP_NOTIFICATION,
  GHOSTTY_ACTION_SET_TITLE,
  GHOSTTY_ACTION_SET_TAB_TITLE,
  GHOSTTY_ACTION_SET_WINDOW_TITLE,
  GHOSTTY_ACTION_PROMPT_TITLE,
  GHOSTTY_ACTION_PWD,
  GHOSTTY_ACTION_MOUSE_SHAPE,
  GHOSTTY_ACTION_MOUSE_VISIBILITY,
  GHOSTTY_ACTION_MOUSE_OVER_LINK,
  GHOSTTY_ACTION_RENDERER_HEALTH,
  GHOSTTY_ACTION_OPEN_CONFIG,
  GHOSTTY_ACTION_QUIT_TIMER,
  GHOSTTY_ACTION_FLOAT_WINDOW,
  GHOSTTY_ACTION_SECURE_INPUT,
  GHOSTTY_ACTION_KEY_SEQUENCE,
  GHOSTTY_ACTION_KEY_TABLE,
  GHOSTTY_ACTION_COLOR_CHANGE,
  GHOSTTY_ACTION_RELOAD_CONFIG,
  GHOSTTY_ACTION_CONFIG_CHANGE,
  GHOSTTY_ACTION_CLOSE_WINDOW,
  GHOSTTY_ACTION_RING_BELL,
  GHOSTTY_ACTION_SELECTION_CHANGED,
  GHOSTTY_ACTION_UNDO,
  GHOSTTY_ACTION_REDO,
  GHOSTTY_ACTION_CHECK_FOR_UPDATES,
  GHOSTTY_ACTION_OPEN_URL,
  GHOSTTY_ACTION_SHOW_CHILD_EXITED,
  GHOSTTY_ACTION_PROGRESS_REPORT,
  GHOSTTY_ACTION_SHOW_ON_SCREEN_KEYBOARD,
  GHOSTTY_ACTION_COMMAND_FINISHED,
  GHOSTTY_ACTION_START_SEARCH,
  GHOSTTY_ACTION_END_SEARCH,
  GHOSTTY_ACTION_SEARCH_TOTAL,
  GHOSTTY_ACTION_SEARCH_SELECTED,
  GHOSTTY_ACTION_READONLY,
  GHOSTTY_ACTION_COPY_TITLE_TO_CLIPBOARD,
  GHOSTTY_ACTION_MOVE_TAB_TO_NEW_WINDOW,
  GHOSTTY_ACTION_POLTERGEIST_MARK,
  GHOSTTY_ACTION_POLTERGEIST_CLOSE,
  GHOSTTY_ACTION_POLTERGEIST_TAB_PANES,
  GHOSTTY_ACTION_POLTERGEIST_LAYOUT,
  GHOSTTY_ACTION_HISTORY_FILENAME,
  GHOSTTY_ACTION_POLTERGEIST_GROUPING,
  GHOSTTY_ACTION_SCREENSHOT,
  GHOSTTY_ACTION_POLTERGEIST_SCREENSHOT,
  GHOSTTY_ACTION_CONTROL_ROOM_CHANGED,
  GHOSTTY_ACTION_TOGGLE_POLTERGEIST_CONTROL_ROOM,
  GHOSTTY_ACTION_CONTROL_ROOM_ALERT,
  GHOSTTY_ACTION_PANE_STACK,
  GHOSTTY_ACTION_POLTER_TAB_MOVE,
  GHOSTTY_ACTION_POLTER_HIGHLIGHT,
  GHOSTTY_ACTION_POLTERGEIST_PANE,
  GHOSTTY_ACTION_POLTERGEIST_NEW_STACKED,
  GHOSTTY_ACTION_POLTERGEIST_MOVE_PANE,
  GHOSTTY_ACTION_POLTERGEIST_NEW_MANAGED_TAB,
  GHOSTTY_ACTION_POLTERGEIST_FINISH_MANAGED_TAB,
} ghostty_action_tag_e;

typedef union {
  ghostty_action_new_split_s new_split;
  ghostty_action_fullscreen_e toggle_fullscreen;
  ghostty_action_move_tab_s move_tab;
  ghostty_action_goto_tab_e goto_tab;
  ghostty_action_goto_split_e goto_split;
  ghostty_action_goto_window_e goto_window;
  ghostty_action_resize_split_s resize_split;
  ghostty_action_size_limit_s size_limit;
  ghostty_action_initial_size_s initial_size;
  ghostty_action_cell_size_s cell_size;
  ghostty_action_scrollbar_s scrollbar;
  ghostty_action_inspector_e inspector;
  ghostty_action_export_terminal_io_s export_terminal_io;
  ghostty_action_desktop_notification_s desktop_notification;
  ghostty_action_set_title_s set_title;
  ghostty_action_set_title_s set_tab_title;
  ghostty_action_prompt_title_e prompt_title;
  ghostty_action_pwd_s pwd;
  ghostty_action_new_tab_s new_tab;
  ghostty_action_mouse_shape_e mouse_shape;
  ghostty_action_mouse_visibility_e mouse_visibility;
  ghostty_action_mouse_over_link_s mouse_over_link;
  ghostty_action_renderer_health_e renderer_health;
  ghostty_action_quit_timer_e quit_timer;
  ghostty_action_float_window_e float_window;
  ghostty_action_secure_input_e secure_input;
  ghostty_action_key_sequence_s key_sequence;
  ghostty_action_key_table_s key_table;
  ghostty_action_color_change_s color_change;
  ghostty_action_reload_config_s reload_config;
  ghostty_action_config_change_s config_change;
  ghostty_action_open_url_s open_url;
  ghostty_action_close_tab_mode_e close_tab_mode;
  ghostty_surface_message_childexited_s child_exited;
  ghostty_action_progress_report_s progress_report;
  ghostty_action_command_finished_s command_finished;
  ghostty_action_start_search_s start_search;
  ghostty_action_search_total_s search_total;
  ghostty_action_search_selected_s search_selected;
  ghostty_action_readonly_e readonly;
  ghostty_action_open_config_e open_config;
  ghostty_action_poltergeist_mark_s poltergeist_mark;
  ghostty_action_poltergeist_close_s poltergeist_close;
  ghostty_action_poltergeist_tab_panes_s poltergeist_tab_panes;
  ghostty_action_poltergeist_grouping_s poltergeist_grouping;
  ghostty_action_poltergeist_layout_s poltergeist_layout;
  ghostty_action_poltergeist_screenshot_s poltergeist_screenshot;
  ghostty_action_history_filename_s history_filename;
  ghostty_action_control_room_changed_s control_room_changed;
  ghostty_action_control_room_alert_s control_room_alert;
  ghostty_action_pane_stack_e pane_stack;
  ghostty_action_polter_tab_move_s polter_tab_move;
  ghostty_action_polter_highlight_s polter_highlight;
  ghostty_action_poltergeist_pane_s poltergeist_pane;
  ghostty_action_poltergeist_new_stacked_s poltergeist_new_stacked;
  ghostty_action_poltergeist_move_pane_s poltergeist_move_pane;
  ghostty_action_poltergeist_new_managed_tab_s poltergeist_new_managed_tab;
  ghostty_action_poltergeist_finish_managed_tab_s poltergeist_finish_managed_tab;
} ghostty_action_u;

typedef struct {
  ghostty_action_tag_e tag;
  ghostty_action_u action;
} ghostty_action_s;

typedef void (*ghostty_runtime_wakeup_cb)(void*);
typedef ghostty_clipboard_read_result_e (*ghostty_runtime_read_clipboard_cb)(
    void*,
    ghostty_clipboard_e,
    void*,
    const char* const*,
    size_t,
    bool);
typedef void (*ghostty_runtime_confirm_read_clipboard_cb)(
    void*,
    const ghostty_clipboard_confirm_s*,
    void*,
    ghostty_clipboard_request_e);
typedef void (*ghostty_runtime_write_clipboard_cb)(void*,
                                                   ghostty_clipboard_e,
                                                   const ghostty_clipboard_content_s*,
                                                   size_t,
                                                   bool);
typedef void (*ghostty_runtime_close_surface_cb)(void*, bool);
typedef bool (*ghostty_runtime_action_cb)(ghostty_app_t,
                                          ghostty_target_s,
                                          ghostty_action_s);

typedef struct {
  void* userdata;
  bool supports_selection_clipboard;
  ghostty_runtime_wakeup_cb wakeup_cb;
  ghostty_runtime_action_cb action_cb;
  ghostty_runtime_read_clipboard_cb read_clipboard_cb;
  ghostty_runtime_confirm_read_clipboard_cb confirm_read_clipboard_cb;
  ghostty_runtime_write_clipboard_cb write_clipboard_cb;
  ghostty_runtime_close_surface_cb close_surface_cb;
} ghostty_runtime_config_s;

// apprt.ipc.Target.Key
typedef enum {
  GHOSTTY_IPC_TARGET_CLASS,
  GHOSTTY_IPC_TARGET_DETECT,
} ghostty_ipc_target_tag_e;

typedef union {
  char *klass;
} ghostty_ipc_target_u;

typedef struct {
  ghostty_ipc_target_tag_e tag;
  ghostty_ipc_target_u target;
} chostty_ipc_target_s;

// apprt.ipc.Action.NewWindow
typedef struct {
  // This should be a null terminated list of strings.
  const char **arguments;
} ghostty_ipc_action_new_window_s;

typedef union {
  ghostty_ipc_action_new_window_s new_window;
} ghostty_ipc_action_u;

// apprt.ipc.Action.Key
typedef enum {
  GHOSTTY_IPC_ACTION_NEW_WINDOW,
  GHOSTTY_IPC_ACTION_NEW_TAB,
  GHOSTTY_IPC_ACTION_TOGGLE_QUICK_TERMINAL,
} ghostty_ipc_action_tag_e;

//-------------------------------------------------------------------
// Published API

GHOSTTY_API int ghostty_init(uintptr_t, char**);
GHOSTTY_API void ghostty_cli_try_action(void);
GHOSTTY_API ghostty_info_s ghostty_info(void);
GHOSTTY_API const char* ghostty_translate(const char*);
GHOSTTY_API const char* ghostty_translate_locale(void);
GHOSTTY_API void ghostty_string_free(ghostty_string_s);

GHOSTTY_API ghostty_config_t ghostty_config_new();
GHOSTTY_API void ghostty_config_free(ghostty_config_t);
GHOSTTY_API ghostty_config_t ghostty_config_clone(ghostty_config_t);
GHOSTTY_API void ghostty_config_load_cli_args(ghostty_config_t);
GHOSTTY_API void ghostty_config_load_file(ghostty_config_t, const char*);
GHOSTTY_API void ghostty_config_load_default_files(ghostty_config_t);
GHOSTTY_API void ghostty_config_load_recursive_files(ghostty_config_t);
GHOSTTY_API void ghostty_config_finalize(ghostty_config_t);
GHOSTTY_API bool ghostty_config_get(ghostty_config_t, void*, const char*, uintptr_t);
GHOSTTY_API ghostty_input_trigger_s ghostty_config_trigger(ghostty_config_t,
                                                              const char*,
                                                              uintptr_t);
GHOSTTY_API bool ghostty_config_key_is_binding(ghostty_config_t, ghostty_input_key_s);

// The keybind listing. See ghostty_keybind_s for what a row is and for what
// this deliberately does not carry.
//
// Rows come in a fixed order: every binding, in the order the configuration
// declared it, then every action that never appeared, in declaration order.
// Both halves are deterministic, so an index means the same row across calls
// against the same config.
//
// **Only the root binding set.** Named key tables are not walked, while the
// `+list-keybinds` CLI action does walk them -- so for a configuration that
// uses key tables the two will report different totals. Whether any real
// configuration uses them was not measured, which is not the same as saying
// none does.
GHOSTTY_API uint32_t ghostty_config_keybind_count(ghostty_config_t);
GHOSTTY_API ghostty_keybind_s ghostty_config_keybind(ghostty_config_t, uint32_t);
GHOSTTY_API const char* ghostty_config_action_title(ghostty_config_t, const char*, size_t);
GHOSTTY_API uint32_t ghostty_config_diagnostics_count(ghostty_config_t);
GHOSTTY_API ghostty_diagnostic_s ghostty_config_get_diagnostic(ghostty_config_t, uint32_t);
GHOSTTY_API ghostty_string_s ghostty_config_open_path(void);

GHOSTTY_API ghostty_app_t ghostty_app_new(const ghostty_runtime_config_s*,
                                             ghostty_config_t);
GHOSTTY_API void ghostty_app_free(ghostty_app_t);
GHOSTTY_API void ghostty_app_quitting(ghostty_app_t);
// macOS main thread only. Synchronously cancels and disables managed tab
// submissions for this App. The host retains ownership of the handle.
GHOSTTY_API void ghostty_app_cancel_managed_tabs(ghostty_app_t app);
// The personas the user has defined, for building a menu from. Same "write
// what fits, return the real total" rule as above; `buf` may be NULL when
// `cap` is 0. The strings belong to the core and are valid until the next
// call or the next write to the role library -- copy them before doing
// anything else.
GHOSTTY_API uintptr_t ghostty_app_personas(ghostty_app_t, ghostty_persona_s*, uintptr_t);
// What is installed on this machine that a persona does not cover, as JSON.
// Read only: these are listed so the user can see where a persona stops, and
// Polter changes none of them. `stale` is NOT an empty list -- an interface
// that draws them the same way tells the user nothing is installed here.
GHOSTTY_API uintptr_t ghostty_app_persona_hosts(ghostty_app_t, char*, uintptr_t);

// The control room's snapshot, as JSON (src/poltergeist/ControlRoom.zig has
// the shape): every row, count, order and glyph already decided. Same buffer
// rule as ghostty_surface_persona_face. Fetch it when
// GHOSTTY_ACTION_CONTROL_ROOM_CHANGED arrives and at no other time; zero
// bytes means none has been worked out yet. App thread only.
GHOSTTY_API uintptr_t ghostty_app_control_snapshot(ghostty_app_t, char*, uintptr_t);

// Something the person did in the control room: one JSON request
// (src/poltergeist/ControlAct.zig lists them and every refusal). False, with
// the refusal's name in `err` (NUL-terminated, cut to `cap`), when it was not
// done -- and then no key reached any terminal. The request carries the
// `since_ms` and `event_ms` of the row it was made on; the core refuses when
// they no longer hold. There is no field for who is asking: calling this is
// being the person. App thread only.
GHOSTTY_API bool ghostty_app_control_act(ghostty_app_t, const char*, uintptr_t, char*, uintptr_t);

// One page of the control room's right side, as JSON: the answer to `req`,
// one JSON request ({"page":"resources",...} or {"page":"tasks",...}; task
// 2015). Same buffer rule as ghostty_app_control_snapshot, and a second call
// with the same request gives the same answer, so a host may ask for the
// length first. Zero bytes means the core has no answer yet: draw nothing.
// App thread only.
GHOSTTY_API uintptr_t ghostty_app_control_page(ghostty_app_t, const char*, uintptr_t, char*, uintptr_t);

// Web Debugger consent for native UI only. Call on the app thread.
// Pending copies a JSON snapshot using the control snapshot buffer rule.
// Zero means no available request or insufficient buffer. Supply room for
// a trailing NUL in addition to the reported size. A snapshot contains opaque
// request and candidate IDs plus task, seat, terminal and session/dispatch
// generations. Integers are JSON integer tokens and must be decoded as u64.
GHOSTTY_API uintptr_t ghostty_app_web_debugger_pending(ghostty_app_t, char*, uintptr_t);
// Status values: 0 invalid, 1 pending, 2 awaiting redemption, 3 sharing.
GHOSTTY_API uint32_t ghostty_app_web_debugger_status(ghostty_app_t, uint64_t);
GHOSTTY_API bool ghostty_app_web_debugger_confirm(ghostty_app_t, uint64_t, uint64_t);
GHOSTTY_API bool ghostty_app_web_debugger_revoke(ghostty_app_t, uint64_t);
// Independent native authorization for browser attach. The pending snapshot
// carries a mandatory scope string: observe, control, or interact.
// Interact permits requests for per-operation confirmation in Chrome.
// Same snapshot buffer rule as error-count consent. Status is 0 invalid,
// 1 pending, or 3 active. Call on the app thread.
GHOSTTY_API uintptr_t ghostty_app_attach_debugger_pending(ghostty_app_t, char*, uintptr_t);
GHOSTTY_API uint32_t ghostty_app_attach_debugger_status(ghostty_app_t, uint64_t);
GHOSTTY_API bool ghostty_app_attach_debugger_confirm(ghostty_app_t, uint64_t, uint64_t);
GHOSTTY_API bool ghostty_app_attach_debugger_revoke(ghostty_app_t, uint64_t);
// Native instance selection before a task's browser authorization. Zero
// means no offer. Roles are 1 error count, 2 DOM summary, 3 browser debugging.
// Only a user action on the App thread may call choose.
GHOSTTY_API uint64_t ghostty_app_web_host_offer(ghostty_app_t, uint32_t*);
GHOSTTY_API bool ghostty_app_web_host_choose(ghostty_app_t, uint64_t, bool);
// Expensive signature check. Call off the App thread; the static basename
// is returned only for a sealed, configured release.
GHOSTTY_API const char* ghostty_web_host_agent_plist_name(void);
// App thread. Pass true only after the system reports the service enabled.
// A global disable must wait for stopped before unregistering the agent.
GHOSTTY_API void ghostty_app_web_host_service_enabled(ghostty_app_t, bool);
GHOSTTY_API bool ghostty_app_web_host_service_stopped(ghostty_app_t);
// The five `files_*` requests, for a host and not for an agent: reading and
// editing one file of a working directory through a capability ticket
// (src/poltergeist/files/Tickets.zig, task 2573; the hosts' own door is
// task 2628). `req` is one JSON request, the same text the socket carries --
// {"method":"files_resolve","params":{"token":...,"rel":...}} and its five
// siblings -- and the answer is the same JSON the socket would have carried.
// Same buffer rule as ghostty_app_control_snapshot, and a second call with
// the same request gives the same answer, so a host may ask for the length
// first. **Zero bytes for a request that is not one of the six**: a host
// that asks for something else is told nothing rather than answered with
// somebody else's shape. Refusals come back as {"refused":...,"why":...},
// which is what the ticket itself answers with. App thread only.
GHOSTTY_API uintptr_t ghostty_app_files(ghostty_app_t, const char*, uintptr_t, char*, uintptr_t);
// A chat tab's read (task 2778, slice 3): `req` is one JSON request in the
// shape the socket carries -- {"method":"group_read","params":{…}} -- and the
// answer is JSON. Same buffer rule as ghostty_app_files, and a second call
// with the same request gives the same answer, so asking the size first with
// cap 0 is safe: **a read changes nothing.** Only `group_read` is accepted
// here; anything else is refused rather than served -- this is a chat tab's
// door, not a second way to call every tool an agent has.
//
// **An app-level door, taking no surface.** A person's group chat is not a
// property of any terminal: there may be no supervisor and no terminal in
// sight at all, and a door that named one would make the window's own chat
// depend on a terminal that may not exist. So this hangs off ghostty_app_t,
// as the door above does. Who is asking is **the person at the keyboard** --
// only the host can call it (an agent has no C ABI), the rule
// ghostty_app_control_act states -- and the request carries no field naming a
// caller, so a tab cannot read as somebody else. `group_read` here does not
// move that person's cursor -- a window is not a member -- and the reply
// carries `cursor`, `since`, `next` and `more`.
// Also accepts chat_metadata, chat_history_begin/poll/cancel (history,
// around, context, reference), and chat_search_begin/poll/cancel. New requests
// are <= 16384 UTF-8 bytes. Replies fit 98304 bytes; pass a 98305-byte buffer
// including NUL. No cap-zero probe. Jobs/tokens are opaque, shared and bounded.
GHOSTTY_API uintptr_t ghostty_app_chat_read(ghostty_app_t, const char*, uintptr_t, char*, uintptr_t);
// Where the person is, as far as the control room goes: whether it is in
// front, and which groups' cards it has on screen, as JSON
// {"in_front":bool,"cards":["group",...]}. Said whenever either changes; the
// notifications of src/poltergeist/ControlNotify.zig are not sent about a card
// in sight. False, with the error's name in `err`, when it could not be read;
// the last one then stands. App thread only.
GHOSTTY_API bool ghostty_app_control_presence(ghostty_app_t, const char*, uintptr_t, char*, uintptr_t);
// The group a click on a notification raised from a terminal (its
// ghostty_surface_poltergeist_id) opens the control room at: the group it
// supervises, else the first it is in, in the control room's order. Buffer
// rule as above. Zero: it is in no group, and the click goes to its own tab
// and pane. Ask when the notification is raised. App thread only.
GHOSTTY_API uintptr_t ghostty_app_notification_group(ghostty_app_t, uint64_t, char*, uintptr_t);

// The role library and the agent CLIs a role can start. Buffers follow the
// persona rule above: the real length back, one NUL after it when it fits.
// The bool calls write the failing error's name into `err` (NUL-terminated,
// cut to `cap`) and change nothing when they return false. All of these run
// on the app thread; none of them starts a process there.
GHOSTTY_API uintptr_t ghostty_app_persona_catalog(ghostty_app_t, char*, uintptr_t);
GHOSTTY_API bool ghostty_app_persona_put(ghostty_app_t, const char*, uintptr_t, char*, uintptr_t);
GHOSTTY_API bool ghostty_app_persona_delete(ghostty_app_t, const char*, uintptr_t, char*, uintptr_t);
// The squad templates (task 2449, squads slice S3): the same three calls and
// the same buffer rules as the role library above. Host bindings come with S6.
GHOSTTY_API uintptr_t ghostty_app_squad_catalog(ghostty_app_t, char*, uintptr_t);
GHOSTTY_API bool ghostty_app_squad_put(ghostty_app_t, const char*, uintptr_t, char*, uintptr_t);
GHOSTTY_API bool ghostty_app_squad_delete(ghostty_app_t, const char*, uintptr_t, char*, uintptr_t);
// The Agent CLI page (task 2156): the presets, every role, and launchers.json
// -- values and all, for the settings form alone. _put takes one launcher
// object -- the roles it is on for are kept as they are, the role
// library's to change -- and _delete takes a key. _role_launcher_set
// (role, key, on) is the role library ticking one for a role (v3). Same
// rules as the persona calls above.
GHOSTTY_API uintptr_t ghostty_app_launchers(ghostty_app_t, char*, uintptr_t);
GHOSTTY_API bool ghostty_app_launcher_put(ghostty_app_t, const char*, uintptr_t, char*, uintptr_t);
GHOSTTY_API bool ghostty_app_launcher_delete(ghostty_app_t, const char*, uintptr_t, char*, uintptr_t);
GHOSTTY_API bool ghostty_app_role_launcher_set(ghostty_app_t, const char*, uintptr_t, const char*, uintptr_t, bool, char*, uintptr_t);
// Official roles and skills (the ones Polter ships). What a person changes in
// one is kept as an override and can be put back; these calls are the role
// library's alone -- no agent tool reaches them.
//
// _restore(key, key_len, everything, err, cap): put an official role back.
// False with "OverridesUnreadable" in err when the file of changes cannot be
// read at all; calling again with everything=true moves that file aside and
// puts every official role and skill back, so ask the person first.
// _adopt(key, ...): keep a role from the catalog's "shadowed" list as the
// person's own, under a new key.
GHOSTTY_API bool ghostty_app_persona_restore(ghostty_app_t, const char*, uintptr_t, bool, char*, uintptr_t);
GHOSTTY_API bool ghostty_app_persona_adopt(ghostty_app_t, const char*, uintptr_t, char*, uintptr_t);
// _acknowledge(key, ...): "keep mine" for a role whose official.state is
// modified_stale; it goes back to modified and the person's changes stay.
GHOSTTY_API bool ghostty_app_persona_acknowledge(ghostty_app_t, const char*, uintptr_t, char*, uintptr_t);
// Every shipped skill as JSON: {"error":null|"...","skills":[{"name",
// "description","state","reason","source","shipped"}]|null}. "skills" is null,
// not empty, when what ships could not be listed.
GHOSTTY_API uintptr_t ghostty_app_official_skills(ghostty_app_t, char*, uintptr_t);
// _put(name, name_len, text, text_len, err, cap): text is the whole file.
GHOSTTY_API bool ghostty_app_official_skill_put(ghostty_app_t, const char*, uintptr_t, const char*, uintptr_t, char*, uintptr_t);
GHOSTTY_API bool ghostty_app_official_skill_restore(ghostty_app_t, const char*, uintptr_t, char*, uintptr_t);
// _acknowledge(name, ...): "keep mine" for a skill whose state is
// modified_stale; it goes back to modified and the person's text stays.
GHOSTTY_API bool ghostty_app_official_skill_acknowledge(ghostty_app_t, const char*, uintptr_t, char*, uintptr_t);
GHOSTTY_API uintptr_t ghostty_app_agent_clis(ghostty_app_t, bool, char*, uintptr_t);
// Plugins, for the settings window: the list is the document `plugin_list`
// answers with (same buffer rule). The test is `plugin_test` with no
// terminal asking; call it once -- it sends -- and its report, or on false
// the error's name, is cut to fit the buffer. Configure is the writer
// `plugin_configure` uses, as the user: key, then settings JSON
// {"enabled":bool,"params":{"name":"value"}}; on true the buffer holds how
// the resident copy stands (`already_running` = takes effect on restart),
// on false the error's name. Call it once; it writes.
GHOSTTY_API uintptr_t ghostty_app_plugin_list(ghostty_app_t, char*, uintptr_t);
GHOSTTY_API bool ghostty_app_plugin_test(ghostty_app_t, const char*, uintptr_t, char*, uintptr_t);
GHOSTTY_API bool ghostty_app_plugin_configure(ghostty_app_t, const char*, uintptr_t, const char*, uintptr_t, char*, uintptr_t);

// The settings window's General section (dev-docs/poltergeist/settings.md
// §7.2), as JSON; the shape is documented at `writeJson` in
// src/config/form.zig. Same buffer rule as the persona calls. Read from the
// files on disk each call, so call it again when the window takes focus.
GHOSTTY_API uintptr_t ghostty_app_config_form(ghostty_app_t, char*, uintptr_t);
GHOSTTY_API uintptr_t ghostty_app_storage_usage(ghostty_app_t, char*, uintptr_t);
GHOSTTY_API uintptr_t ghostty_app_storage_clear(ghostty_app_t,
                                                const char*,
                                                uintptr_t,
                                                char*,
                                                uintptr_t);
// Set one key in the main config file: (key, key_len, value, value_len,
// buf, cap). A NULL value restores the default. The result is JSON
// (`setJson` in src/config/form.zig) under the same buffer rule, but the
// write happens once per call: when the result did not fit, read it with
// ghostty_app_config_set_result instead of calling again. Reloading the
// config afterwards is the host's, through its usual reload path.
GHOSTTY_API uintptr_t ghostty_app_config_set(ghostty_app_t,
                                             const char*,
                                             uintptr_t,
                                             const char*,
                                             uintptr_t,
                                             char*,
                                             uintptr_t);
GHOSTTY_API uintptr_t ghostty_app_config_set_result(ghostty_app_t, char*, uintptr_t);
// The settings search (dev-docs/poltergeist/screenshot.md §12.2): (entries,
// entries_len, query, query_len, buf, cap). `entries` is a JSON array of
// {"name","aliases","key","summary","choices"}, one per thing the search can
// find, in the order they are drawn; the result is {"hits":[{"index","rank"}]}
// under the same buffer rule, best first. Pure: it reads nothing but its
// arguments.
GHOSTTY_API uintptr_t ghostty_app_config_form_search(ghostty_app_t,
                                                     const char*,
                                                     uintptr_t,
                                                     const char*,
                                                     uintptr_t,
                                                     char*,
                                                     uintptr_t);
GHOSTTY_API void ghostty_app_tick(ghostty_app_t);
GHOSTTY_API void* ghostty_app_userdata(ghostty_app_t);
GHOSTTY_API void ghostty_app_set_focus(ghostty_app_t, bool);
GHOSTTY_API bool ghostty_app_key(ghostty_app_t, ghostty_input_key_s);
GHOSTTY_API void ghostty_app_keyboard_changed(ghostty_app_t);
GHOSTTY_API void ghostty_app_open_config(ghostty_app_t);
GHOSTTY_API void ghostty_app_update_config(ghostty_app_t, ghostty_config_t);
GHOSTTY_API bool ghostty_app_needs_confirm_quit(ghostty_app_t);
GHOSTTY_API bool ghostty_app_has_global_keybinds(ghostty_app_t);

// Answer a GHOSTTY_ACTION_POLTERGEIST_SCREENSHOT that was answered PENDING.
// Once per token, on the app (UI) thread. `result` is DONE or REFUSED and
// `json` is what the out buffer would have held; it is copied before this
// returns. A token that is not waiting -- answered already, or timed out --
// is ignored.
GHOSTTY_API void ghostty_app_poltergeist_screenshot_complete(
    ghostty_app_t,
    uint64_t token,
    ghostty_action_poltergeist_screenshot_result_e result,
    const char* json,
    uintptr_t len);
GHOSTTY_API void ghostty_app_set_color_scheme(ghostty_app_t, ghostty_color_scheme_e);

GHOSTTY_API ghostty_surface_config_s ghostty_surface_config_new();
// Save the surface's scrollback to `path` (absolute, UTF-8) for a project.
// Returns true once the request is queued; the file is written later, on the
// surface's IO thread, atomically. Writes nothing (and removes `path`) when
// project-scrollback-limit-bytes is 0.
GHOSTTY_API bool ghostty_surface_capture_scrollback(ghostty_surface_t, const char*);
// Keep the surface's scrollback journaled at `path` from now on: a file core
// writes itself, every project-scrollback-autosave-interval when there is
// something new, on close, and on ghostty_surface_capture_scrollback to the
// same path. NULL stops. `path` is absolute UTF-8 ending in ".snap"; while
// the journal is on, core owns that file -- do not write or delete it.
//
// Returns true once the request is queued, false for a bad path or no
// memory. **true does not mean the journal is being written**: the core log
// says "scrollback journal active path=..." when it first is, and nothing
// before that line is evidence that it works.
//
// While this surface is already journaling to `path`, setting the same path
// again does nothing. A surface restored from scrollback_restore has no
// journal yet, so calling this for it is not a repeat: it starts one, and the
// first write rewrites the file from the restored state.
//
// Setting another path stops the old journal and leaves its file where it
// is. The host numbers these files, one per pane for the pane's life, so only
// the host knows whether the old one is still wanted -- the host removes it.
GHOSTTY_API bool ghostty_surface_set_scrollback_journal(ghostty_surface_t, const char*);

GHOSTTY_API ghostty_surface_t ghostty_surface_new(ghostty_app_t,
                                                     const ghostty_surface_config_s*);
// macOS main thread only, during the managed-tab action. The options
// describe a tab view, with no command, input, environment, cwd, restore, or
// wait_after_command overrides. A failed claim returns NULL without fallback.
GHOSTTY_API ghostty_surface_t ghostty_surface_new_managed_cli(
    ghostty_app_t, const ghostty_surface_config_s*, uint64_t plan_id);
// Main-thread only, after publishing the exact provisional surface and
// before returning from FINISH_MANAGED_TAB(commit=true). On false, keep
// the host's pending transaction for rollback. Does not call the host.
GHOSTTY_API bool ghostty_surface_confirm_managed_tab(
    ghostty_surface_t, uint64_t plan_id);
// Main thread, with the host still owning the exact surface handle.
// 0: no matching rollback. 1: detach UI and retain the handle.
// 2: detach UI if needed and release the handle once on the main thread.
GHOSTTY_API uint8_t ghostty_surface_managed_rollback_state(
    ghostty_surface_t, uint64_t plan_id);
// Why the last ghostty_surface_new on this app returned NULL, as text an apprt
// can show a person: the error's name, then what the failing code knew (for
// OpenGL on Windows, the driver that was there and the version it offered).
// "" when the last surface did not fail. Valid until the next
// ghostty_surface_new on the same app. See src/apprt/failure.zig.
GHOSTTY_API const char* ghostty_app_last_error(ghostty_app_t);
GHOSTTY_API void ghostty_surface_free(ghostty_surface_t);
GHOSTTY_API void* ghostty_surface_userdata(ghostty_surface_t);
GHOSTTY_API ghostty_app_t ghostty_surface_app(ghostty_surface_t);
GHOSTTY_API ghostty_surface_config_s ghostty_surface_inherited_config(ghostty_surface_t, ghostty_surface_context_e);
GHOSTTY_API void ghostty_surface_update_config(ghostty_surface_t, ghostty_config_t);
GHOSTTY_API bool ghostty_surface_needs_confirm_quit(ghostty_surface_t);
GHOSTTY_API bool ghostty_surface_process_exited(ghostty_surface_t);
GHOSTTY_API void ghostty_surface_refresh(ghostty_surface_t);
GHOSTTY_API void ghostty_surface_draw(ghostty_surface_t);
GHOSTTY_API void ghostty_surface_set_content_scale(ghostty_surface_t, double, double);
GHOSTTY_API void ghostty_surface_set_focus(ghostty_surface_t, bool);
GHOSTTY_API void ghostty_surface_set_occlusion(ghostty_surface_t, bool);
GHOSTTY_API void ghostty_surface_set_size(ghostty_surface_t, uint32_t, uint32_t);
GHOSTTY_API ghostty_surface_size_s ghostty_surface_size(ghostty_surface_t);
GHOSTTY_API uint64_t ghostty_surface_foreground_pid(ghostty_surface_t);
GHOSTTY_API ghostty_string_s ghostty_surface_tty_name(ghostty_surface_t);
GHOSTTY_API void ghostty_surface_set_color_scheme(ghostty_surface_t,
                                                     ghostty_color_scheme_e);
GHOSTTY_API ghostty_input_mods_e ghostty_surface_key_translation_mods(ghostty_surface_t,
                                                                         ghostty_input_mods_e);
GHOSTTY_API bool ghostty_surface_key(ghostty_surface_t, ghostty_input_key_s);
GHOSTTY_API bool ghostty_surface_key_is_binding(ghostty_surface_t,
                                                   ghostty_input_key_s,
                                                   ghostty_binding_flags_e*);
GHOSTTY_API void ghostty_surface_text(ghostty_surface_t, const char*, uintptr_t);
GHOSTTY_API void ghostty_surface_preedit(ghostty_surface_t, const char*, uintptr_t);
GHOSTTY_API bool ghostty_surface_mouse_captured(ghostty_surface_t);
GHOSTTY_API bool ghostty_surface_mouse_button(ghostty_surface_t,
                                                 ghostty_input_mouse_state_e,
                                                 ghostty_input_mouse_button_e,
                                                 ghostty_input_mods_e);
GHOSTTY_API void ghostty_surface_mouse_pos(ghostty_surface_t,
                                              double,
                                              double,
                                              ghostty_input_mods_e);
GHOSTTY_API void ghostty_surface_mouse_scroll(ghostty_surface_t,
                                                 double,
                                                 double,
                                                 ghostty_input_scroll_mods_t);
GHOSTTY_API void ghostty_surface_mouse_pressure(ghostty_surface_t, uint32_t, double);
GHOSTTY_API void ghostty_surface_ime_point(ghostty_surface_t, double*, double*, double*, double*);
GHOSTTY_API void ghostty_surface_request_close(ghostty_surface_t);
GHOSTTY_API void ghostty_surface_split(ghostty_surface_t, ghostty_action_split_direction_e);
GHOSTTY_API void ghostty_surface_split_focus(ghostty_surface_t,
                                                ghostty_action_goto_split_e);
GHOSTTY_API void ghostty_surface_split_resize(ghostty_surface_t,
                                                 ghostty_action_resize_split_direction_e,
                                                 uint16_t);
GHOSTTY_API void ghostty_surface_split_equalize(ghostty_surface_t);
GHOSTTY_API bool ghostty_surface_binding_action(ghostty_surface_t, const char*, uintptr_t);
// What this terminal is handing out right now, as JSON. Writes what fits and
// returns the real byte count, NOT counting a terminating NUL; when it fits,
// one NUL is written after it, so it may be read by length or as a C string.
// `buf` may be NULL when `cap` is 0, which is how you ask for the size first.
GHOSTTY_API uintptr_t ghostty_surface_persona_face(ghostty_surface_t, char*, uintptr_t);
// Open a tab beside this terminal and start an agent CLI in it wearing a
// role (key, key_len, cli, cli_len; cli may be empty). False, with the
// error's name in the last buffer, when nothing was started.
GHOSTTY_API bool ghostty_surface_persona_launch(ghostty_surface_t, const char*, uintptr_t, const char*, uintptr_t, char*, uintptr_t);
// The terminal id of a surface: the number terminal_list reports for it and
// every tool takes, written "0x%016llx". 0 for NULL; no terminal has 0. The
// surface handle is a pointer and is not this.
GHOSTTY_API uint64_t ghostty_surface_poltergeist_id(ghostty_surface_t);
// The tab this terminal is in was closed while the terminal is kept alive
// (so that the close can be undone). A host that destroys the terminal with
// its tab does not need this.
GHOSTTY_API void ghostty_surface_poltergeist_tab_closed(ghostty_surface_t);
// Whether this terminal is in a window or tab that can show it. A host that
// keeps closed tabs for the undo says so when a tab or a pane inside one
// goes (false) and when either comes back (true); one that destroys a
// terminal with its tab says nothing and needs to say nothing.
GHOSTTY_API void ghostty_surface_poltergeist_housed(ghostty_surface_t, bool);
// Whether the read whose `state` this is -- the pointer read_clipboard_cb
// was handed -- is the person pasting, rather than a program reading the
// clipboard (OSC 52, Kitty) or listing it. Both arrive asking for
// "text/plain". An apprt that serves something other than the clipboard's
// own text for a paste (an image, as the path of a file saved from it) asks
// this first and serves a program only what is really there. False for NULL.
// Valid until the request is completed, denied, or the callback returns
// anything but STARTED.
GHOSTTY_API bool ghostty_clipboard_request_is_paste(const void* state);

GHOSTTY_API void ghostty_surface_complete_clipboard_request(
    ghostty_surface_t,
    const ghostty_clipboard_complete_s*,
    void*);
GHOSTTY_API void ghostty_surface_deny_clipboard_request(ghostty_surface_t,
                                                           void*);
GHOSTTY_API bool ghostty_surface_has_selection(ghostty_surface_t);
GHOSTTY_API bool ghostty_surface_read_selection(ghostty_surface_t, ghostty_text_s*);

GHOSTTY_API bool ghostty_surface_read_text(ghostty_surface_t,
                                              ghostty_selection_s,
                                              ghostty_text_s*);
GHOSTTY_API void ghostty_surface_free_text(ghostty_surface_t, ghostty_text_s*);

#ifdef __APPLE__
GHOSTTY_API void ghostty_surface_set_display_id(ghostty_surface_t, uint32_t);
GHOSTTY_API void* ghostty_surface_quicklook_font(ghostty_surface_t);
GHOSTTY_API bool ghostty_surface_quicklook_word(ghostty_surface_t, ghostty_text_s*);
#endif

GHOSTTY_API ghostty_inspector_t ghostty_surface_inspector(ghostty_surface_t);
GHOSTTY_API void ghostty_inspector_free(ghostty_surface_t);
GHOSTTY_API void ghostty_inspector_set_focus(ghostty_inspector_t, bool);
GHOSTTY_API void ghostty_inspector_set_content_scale(ghostty_inspector_t, double, double);
GHOSTTY_API void ghostty_inspector_set_size(ghostty_inspector_t, uint32_t, uint32_t);
GHOSTTY_API void ghostty_inspector_mouse_button(ghostty_inspector_t,
                                                   ghostty_input_mouse_state_e,
                                                   ghostty_input_mouse_button_e,
                                                   ghostty_input_mods_e);
GHOSTTY_API void ghostty_inspector_mouse_pos(ghostty_inspector_t, double, double);
GHOSTTY_API void ghostty_inspector_mouse_scroll(ghostty_inspector_t,
                                                   double,
                                                   double,
                                                   ghostty_input_scroll_mods_t);
GHOSTTY_API void ghostty_inspector_key(ghostty_inspector_t,
                                          ghostty_input_action_e,
                                          ghostty_input_key_e,
                                          ghostty_input_mods_e);
GHOSTTY_API void ghostty_inspector_text(ghostty_inspector_t, const char*);

#ifdef __APPLE__
GHOSTTY_API bool ghostty_inspector_metal_init(ghostty_inspector_t, void*);
GHOSTTY_API void ghostty_inspector_metal_render(ghostty_inspector_t, void*, void*);
GHOSTTY_API bool ghostty_inspector_metal_shutdown(ghostty_inspector_t);
#endif

// The OpenGL3 backend. The caller must make its inspector's GL context
// current before calling any of these. Unlike the Metal backend above,
// this is not gated behind a platform #ifdef: which platforms actually
// link the OpenGL3 backend into the build is a build.zig decision (see
// backend-opengl3 in src/build/SharedDeps.zig), not a header decision.
GHOSTTY_API bool ghostty_inspector_opengl_init(ghostty_inspector_t);
GHOSTTY_API void ghostty_inspector_opengl_render(ghostty_inspector_t);
GHOSTTY_API void ghostty_inspector_opengl_shutdown(ghostty_inspector_t);

// APIs I'd like to get rid of eventually but are still needed for now.
// Don't use these unless you know what you're doing.
GHOSTTY_API void ghostty_set_window_background_blur(ghostty_app_t, void*);

// Benchmark API, if available.
GHOSTTY_API bool ghostty_benchmark_cli(const char*, const char*);

#ifdef __cplusplus
}
#endif

#endif /* GHOSTTY_H */
