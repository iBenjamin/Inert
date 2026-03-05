#ifndef INERT_H
#define INERT_H

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct InertTerminal InertTerminal;

// Lifecycle
InertTerminal* inert_terminal_new(uint16_t cols, uint16_t rows);
void inert_terminal_destroy(InertTerminal* handle);

// Resize
void inert_terminal_resize(InertTerminal* handle, uint16_t cols, uint16_t rows);

// Keyboard input — write raw bytes to PTY
void inert_terminal_key_input(InertTerminal* handle, const uint8_t* data, size_t len);

// Mouse input (SGR mode)
void inert_terminal_mouse_input(InertTerminal* handle, uint8_t button, uint16_t col, uint16_t row, bool pressed);

// Grid access — lock before reading, unlock after
void inert_terminal_lock(InertTerminal* handle);
void inert_terminal_unlock(InertTerminal* handle);
const void* inert_terminal_get_cells(InertTerminal* handle);
uint16_t inert_terminal_get_cols(InertTerminal* handle);
uint16_t inert_terminal_get_rows(InertTerminal* handle);

// Cursor
uint16_t inert_terminal_get_cursor_col(InertTerminal* handle);
uint16_t inert_terminal_get_cursor_row(InertTerminal* handle);
bool inert_terminal_get_cursor_visible(InertTerminal* handle);

// Ring buffer scroll offset (needed for correct cell indexing)
uint16_t inert_terminal_get_scroll_top(InertTerminal* handle);

// Dirty tracking
bool inert_terminal_is_dirty(InertTerminal* handle);
void inert_terminal_clear_dirty(InertTerminal* handle);

// Mode queries
bool inert_terminal_get_bracketed_paste(InertTerminal* handle);
bool inert_terminal_get_cursor_key_mode(InertTerminal* handle);

// Window title (valid between lock/unlock)
const uint8_t* inert_terminal_get_title(InertTerminal* handle);
uint16_t inert_terminal_get_title_len(InertTerminal* handle);

// Clipboard callback (OSC 52) — data is base64-encoded, len is byte count
void inert_terminal_set_clipboard_fn(InertTerminal* handle, void (*cb)(const uint8_t* data, size_t len));

#ifdef __cplusplus
}
#endif

#endif // INERT_H
