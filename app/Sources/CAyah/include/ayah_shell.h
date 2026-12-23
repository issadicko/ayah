// Chemin rapide du terminal. Voir core/src/shell.rs.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef void (*ayah_data_cb)(void *ctx, const uint8_t *data, size_t len);
typedef void (*ayah_exit_cb)(void *ctx, int32_t code);

bool ayah_shell_attach(uint64_t id, void *ctx, ayah_data_cb on_data, ayah_exit_cb on_exit);
bool ayah_shell_write(uint64_t id, const uint8_t *data, size_t len);
void ayah_shell_resize(uint64_t id, uint32_t cols, uint32_t rows, uint32_t width_px, uint32_t height_px);
void ayah_shell_close(uint64_t id);
void ayah_shell_pause(uint64_t id, bool paused);
