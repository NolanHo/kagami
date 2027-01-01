// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

// Embedded headless wlroots-0.20 Wayland compositor for Kagami:
// - True GPU zero-copy DMA-BUF output capture (wlr_buffer_get_dmabuf -> VA-API DRM_PRIME_2)
// - Native cursor shape interception (wlr_cursor_shape_manager_v1 -> 0ms client NSCursor)
// - Rootless multi-window xdg_toplevel atlas packing + WindowOpened/Updated/Closed callbacks
// - Dedicated thread-safe eventfd wakeup queue for input, resize, and window control

#define _POSIX_C_SOURCE 200809L
#define WLR_USE_UNSTABLE 1

#include <drm_fourcc.h>
#include <errno.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <time.h>
#include <unistd.h>

#include <wayland-server-core.h>
#include <wlr/backend/headless.h>
#include <wlr/interfaces/wlr_keyboard.h>
#include <wlr/render/allocator.h>
#include <wlr/render/dmabuf.h>
#include <wlr/render/wlr_renderer.h>
#include <wlr/types/wlr_compositor.h>
#include <wlr/types/wlr_cursor_shape_v1.h>
#include <wlr/types/wlr_data_device.h>
#include <wlr/types/wlr_keyboard.h>
#include <wlr/types/wlr_output.h>
#include <wlr/types/wlr_output_layout.h>
#include <wlr/types/wlr_scene.h>
#include <wlr/types/wlr_seat.h>
#include <wlr/types/wlr_subcompositor.h>
#include <wlr/types/wlr_xdg_shell.h>
#include <wlr/util/log.h>
#include <xkbcommon/xkbcommon.h>

typedef struct {
  int32_t fds[4];
  uint32_t offsets[4];
  uint32_t strides[4];
  uint32_t n_planes;
  uint32_t drm_fourcc;
  uint64_t modifier;
} KagamiDmabufDesc;

typedef void (*KagamiDmabufFrameCb)(void *user_data, const KagamiDmabufDesc *dma, uint32_t width,
                                    uint32_t height);
typedef void (*KagamiCursorShapeCb)(void *user_data, const char *shape_name);
typedef void (*KagamiWindowEventCb)(void *user_data, int event_kind, uint32_t window_id,
                                    const char *title, const char *app_id, int32_t x, int32_t y,
                                    uint16_t width, uint16_t height);

// event_kind: 0 = opened, 1 = updated, 2 = closed

enum {
  CMD_STOP = 1,
  CMD_POINTER_MOTION = 2,
  CMD_POINTER_BUTTON = 3,
  CMD_POINTER_AXIS = 4,
  CMD_KEY = 5,
  CMD_RESIZE_OUTPUT = 6,
  CMD_RESIZE_WINDOW = 7,
  CMD_CLOSE_WINDOW = 8,
  CMD_FOCUS_WINDOW = 9,
  CMD_REQUEST_FRAME = 10,
};

typedef struct KagamiCmd {
  int kind;
  uint32_t u1;
  uint32_t u2;
  int32_t i1;
  double d1;
  double d2;
  float f1;
  struct KagamiCmd *next;
} KagamiCmd;

typedef struct KagamiCompositor KagamiCompositor;

typedef struct KagamiToplevel {
  struct wl_list link;
  KagamiCompositor *comp;
  struct wlr_xdg_toplevel *xdg_toplevel;
  struct wlr_scene_tree *scene_tree;
  struct wl_listener map;
  struct wl_listener unmap;
  struct wl_listener commit;
  struct wl_listener destroy;
  struct wl_listener set_title;
  uint32_t window_id;
  int32_t pos_x;
  int32_t pos_y;
  uint16_t width;
  uint16_t height;
  bool mapped;
} KagamiToplevel;

struct KagamiCompositor {
  struct wl_display *display;
  struct wl_event_loop *loop;
  struct wlr_backend *backend;
  struct wlr_renderer *renderer;
  struct wlr_allocator *allocator;
  struct wlr_scene *scene;
  struct wlr_output_layout *output_layout;
  struct wlr_scene_output_layout *scene_layout;
  struct wlr_output *output;
  struct wlr_scene_output *scene_output;
  struct wlr_xdg_shell *xdg_shell;
  struct wlr_cursor_shape_manager_v1 *cursor_shape_mgr;
  struct wlr_seat *seat;
  struct wlr_keyboard keyboard;

  struct wl_listener output_frame;
  struct wl_listener output_commit;
  struct wl_listener new_xdg_toplevel;
  struct wl_listener request_cursor_shape;

  struct wl_list toplevels;
  uint32_t next_window_id;
  int32_t shelf_next_x;
  int32_t shelf_next_y;
  int32_t shelf_row_h;

  int width;
  int height;
  int fps;
  float scale;
  char socket_name[128];

  int cmd_efd;
  struct wl_event_source *cmd_source;
  struct wl_event_source *frame_timer;
  pthread_mutex_t cmd_lock;
  KagamiCmd *cmd_head;
  KagamiCmd *cmd_tail;

  void *user_data;
  KagamiDmabufFrameCb on_dmabuf_frame;
  KagamiCursorShapeCb on_cursor_shape;
  KagamiWindowEventCb on_window_event;
};

static uint32_t now_msec(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint32_t)((ts.tv_sec * 1000LL) + (ts.tv_nsec / 1000000LL));
}

static const struct wlr_keyboard_impl kagami_kbd_impl = {
    .name = "kagami-virtual-keyboard",
};

static void notify_window(KagamiToplevel *t, int kind) {
  if (!t->comp->on_window_event) return;
  const char *title = (t->xdg_toplevel && t->xdg_toplevel->title) ? t->xdg_toplevel->title : "";
  const char *app_id =
      (t->xdg_toplevel && t->xdg_toplevel->app_id) ? t->xdg_toplevel->app_id : "";
  t->comp->on_window_event(t->comp->user_data, kind, t->window_id, title, app_id, t->pos_x,
                           t->pos_y, t->width, t->height);
}

static void focus_toplevel(KagamiCompositor *c, KagamiToplevel *t) {
  if (!t || !t->xdg_toplevel || !t->xdg_toplevel->base || !t->xdg_toplevel->base->surface) {
    return;
  }
  if (t->scene_tree) {
    wlr_scene_node_raise_to_top(&t->scene_tree->node);
  }
  wlr_xdg_toplevel_set_activated(t->xdg_toplevel, true);
  struct wlr_keyboard *kb = wlr_seat_get_keyboard(c->seat);
  if (kb) {
    wlr_seat_keyboard_notify_enter(c->seat, t->xdg_toplevel->base->surface, kb->keycodes,
                                   kb->num_keycodes, &kb->modifiers);
  }
}

static void toplevel_handle_map(struct wl_listener *listener, void *data) {
  KagamiToplevel *t = wl_container_of(listener, t, map);
  KagamiCompositor *c = t->comp;
  t->mapped = true;

  struct wlr_box geo = t->xdg_toplevel->base->geometry;
  t->width = geo.width > 0 ? (uint16_t)geo.width : (uint16_t)c->width;
  t->height = geo.height > 0 ? (uint16_t)geo.height : (uint16_t)c->height;

  // Non-overlapping shelf atlas packing for rootless multi-window projection
  if (c->shelf_next_x + t->width > c->width && c->shelf_next_x > 0) {
    c->shelf_next_x = 0;
    c->shelf_next_y += c->shelf_row_h;
    c->shelf_row_h = 0;
  }
  t->pos_x = c->shelf_next_x;
  t->pos_y = c->shelf_next_y;
  c->shelf_next_x += t->width;
  if (t->height > c->shelf_row_h) {
    c->shelf_row_h = t->height;
  }

  if (t->scene_tree) {
    wlr_scene_node_set_position(&t->scene_tree->node, t->pos_x, t->pos_y);
  }
  focus_toplevel(c, t);
  notify_window(t, 0);
}

static void toplevel_handle_unmap(struct wl_listener *listener, void *data) {
  KagamiToplevel *t = wl_container_of(listener, t, unmap);
  if (t->mapped) {
    t->mapped = false;
    notify_window(t, 2);
  }
}

static void toplevel_handle_commit(struct wl_listener *listener, void *data) {
  KagamiToplevel *t = wl_container_of(listener, t, commit);
  if (t->xdg_toplevel->base->initial_commit) {
    wlr_xdg_toplevel_set_size(t->xdg_toplevel, 0, 0);
    return;
  }
  if (!t->mapped) return;
  struct wlr_box geo = t->xdg_toplevel->base->geometry;
  uint16_t nw = geo.width > 0 ? (uint16_t)geo.width : t->width;
  uint16_t nh = geo.height > 0 ? (uint16_t)geo.height : t->height;
  if (nw != t->width || nh != t->height) {
    t->width = nw;
    t->height = nh;
    notify_window(t, 1);
  }
}

static void toplevel_handle_set_title(struct wl_listener *listener, void *data) {
  KagamiToplevel *t = wl_container_of(listener, t, set_title);
  if (t->mapped) {
    notify_window(t, 1);
  }
}

static void toplevel_handle_destroy(struct wl_listener *listener, void *data) {
  KagamiToplevel *t = wl_container_of(listener, t, destroy);
  if (t->mapped) {
    t->mapped = false;
    notify_window(t, 2);
  }
  wl_list_remove(&t->map.link);
  wl_list_remove(&t->unmap.link);
  wl_list_remove(&t->commit.link);
  wl_list_remove(&t->destroy.link);
  wl_list_remove(&t->set_title.link);
  wl_list_remove(&t->link);
  free(t);
}

static void handle_new_xdg_toplevel(struct wl_listener *listener, void *data) {
  KagamiCompositor *c = wl_container_of(listener, c, new_xdg_toplevel);
  struct wlr_xdg_toplevel *xdg_toplevel = data;

  KagamiToplevel *t = calloc(1, sizeof(*t));
  if (!t) return;
  t->comp = c;
  t->xdg_toplevel = xdg_toplevel;
  t->window_id = ++c->next_window_id;
  t->scene_tree = wlr_scene_xdg_surface_create(&c->scene->tree, xdg_toplevel->base);
  if (t->scene_tree) {
    t->scene_tree->node.data = t;
  }

  t->map.notify = toplevel_handle_map;
  wl_signal_add(&xdg_toplevel->base->surface->events.map, &t->map);
  t->unmap.notify = toplevel_handle_unmap;
  wl_signal_add(&xdg_toplevel->base->surface->events.unmap, &t->unmap);
  t->commit.notify = toplevel_handle_commit;
  wl_signal_add(&xdg_toplevel->base->surface->events.commit, &t->commit);
  t->destroy.notify = toplevel_handle_destroy;
  wl_signal_add(&xdg_toplevel->events.destroy, &t->destroy);
  t->set_title.notify = toplevel_handle_set_title;
  wl_signal_add(&xdg_toplevel->events.set_title, &t->set_title);

  wl_list_insert(&c->toplevels, &t->link);
}

static void handle_request_cursor_shape(struct wl_listener *listener, void *data) {
  KagamiCompositor *c = wl_container_of(listener, c, request_cursor_shape);
  struct wlr_cursor_shape_manager_v1_request_set_shape_event *ev = data;
  if (c->on_cursor_shape) {
    const char *name = wlr_cursor_shape_v1_name(ev->shape);
    c->on_cursor_shape(c->user_data, name ? name : "default");
  }
}

static void render_and_commit_output(KagamiCompositor *c) {
  if (!c->scene_output || !c->output) return;
  struct wlr_output_state state;
  wlr_output_state_init(&state);
  if (wlr_scene_output_build_state(c->scene_output, &state, NULL)) {
    wlr_output_commit_state(c->output, &state);
  }
  wlr_output_state_finish(&state);

  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  wlr_scene_output_send_frame_done(c->scene_output, &now);
}

static void handle_output_frame(struct wl_listener *listener, void *data) {
  KagamiCompositor *c = wl_container_of(listener, c, output_frame);
  render_and_commit_output(c);
}

static void handle_output_commit(struct wl_listener *listener, void *data) {
  KagamiCompositor *c = wl_container_of(listener, c, output_commit);
  struct wlr_output_event_commit *ev = data;
  if (!ev->state || !(ev->state->committed & WLR_OUTPUT_STATE_BUFFER) || !ev->state->buffer) {
    return;
  }
  if (!c->on_dmabuf_frame) return;

  struct wlr_dmabuf_attributes dmabuf;
  memset(&dmabuf, 0, sizeof(dmabuf));
  if (wlr_buffer_get_dmabuf(ev->state->buffer, &dmabuf) && dmabuf.n_planes > 0 &&
      dmabuf.n_planes <= 4 && dmabuf.fd[0] >= 0) {
    KagamiDmabufDesc desc;
    memset(&desc, 0, sizeof(desc));
    desc.n_planes = (uint32_t)dmabuf.n_planes;
    desc.drm_fourcc = dmabuf.format;
    desc.modifier = dmabuf.modifier;
    for (int i = 0; i < dmabuf.n_planes; ++i) {
      desc.fds[i] = dmabuf.fd[i];
      desc.offsets[i] = dmabuf.offset[i];
      desc.strides[i] = dmabuf.stride[i];
    }
    c->on_dmabuf_frame(c->user_data, &desc, (uint32_t)dmabuf.width, (uint32_t)dmabuf.height);
  }
}

static int handle_frame_timer(void *data) {
  KagamiCompositor *c = data;
  render_and_commit_output(c);
  int interval_ms = 1000 / (c->fps > 0 ? c->fps : 60);
  if (interval_ms < 4) interval_ms = 4;
  wl_event_source_timer_update(c->frame_timer, interval_ms);
  return 0;
}

static void apply_pointer_motion(KagamiCompositor *c, double x, double y) {
  double sx = 0, sy = 0;
  struct wlr_scene_node *node = wlr_scene_node_at(&c->scene->tree.node, x, y, &sx, &sy);
  struct wlr_surface *surf = NULL;
  if (node && node->type == WLR_SCENE_NODE_BUFFER) {
    struct wlr_scene_buffer *sb = wlr_scene_buffer_from_node(node);
    struct wlr_scene_surface *ss = wlr_scene_surface_try_from_buffer(sb);
    if (ss) surf = ss->surface;
  }
  if (surf) {
    wlr_seat_pointer_notify_enter(c->seat, surf, sx, sy);
    wlr_seat_pointer_notify_motion(c->seat, now_msec(), sx, sy);
  } else {
    wlr_seat_pointer_notify_clear_focus(c->seat);
  }
  wlr_seat_pointer_notify_frame(c->seat);
}

static KagamiToplevel *find_toplevel(KagamiCompositor *c, uint32_t window_id) {
  KagamiToplevel *t;
  wl_list_for_each(t, &c->toplevels, link) {
    if (t->window_id == window_id) return t;
  }
  return NULL;
}

static int handle_cmd_eventfd(int fd, uint32_t mask, void *data) {
  KagamiCompositor *c = data;
  uint64_t val = 0;
  ssize_t ignored = read(fd, &val, sizeof(val));
  (void)ignored;

  pthread_mutex_lock(&c->cmd_lock);
  KagamiCmd *head = c->cmd_head;
  c->cmd_head = NULL;
  c->cmd_tail = NULL;
  pthread_mutex_unlock(&c->cmd_lock);

  while (head) {
    KagamiCmd *cmd = head;
    head = cmd->next;

    switch (cmd->kind) {
      case CMD_STOP:
        wl_display_terminate(c->display);
        break;
      case CMD_POINTER_MOTION:
        apply_pointer_motion(c, cmd->d1, cmd->d2);
        break;
      case CMD_POINTER_BUTTON:
        wlr_seat_pointer_notify_button(c->seat, now_msec(), cmd->u1,
                                       cmd->u2 ? WL_POINTER_BUTTON_STATE_PRESSED
                                               : WL_POINTER_BUTTON_STATE_RELEASED);
        wlr_seat_pointer_notify_frame(c->seat);
        break;
      case CMD_POINTER_AXIS:
        if (cmd->d2 != 0.0) {
          wlr_seat_pointer_notify_axis(c->seat, now_msec(), WL_POINTER_AXIS_VERTICAL_SCROLL,
                                       cmd->d2, 0, WL_POINTER_AXIS_SOURCE_WHEEL,
                                       WL_POINTER_AXIS_RELATIVE_DIRECTION_IDENTICAL);
        }
        if (cmd->d1 != 0.0) {
          wlr_seat_pointer_notify_axis(c->seat, now_msec(), WL_POINTER_AXIS_HORIZONTAL_SCROLL,
                                       cmd->d1, 0, WL_POINTER_AXIS_SOURCE_WHEEL,
                                       WL_POINTER_AXIS_RELATIVE_DIRECTION_IDENTICAL);
        }
        wlr_seat_pointer_notify_frame(c->seat);
        break;
      case CMD_KEY:
        wlr_seat_keyboard_notify_key(
            c->seat, now_msec(), cmd->u1,
            cmd->u2 ? WL_KEYBOARD_KEY_STATE_PRESSED : WL_KEYBOARD_KEY_STATE_RELEASED);
        break;
      case CMD_RESIZE_OUTPUT: {
        c->width = (int)cmd->u1;
        c->height = (int)cmd->u2;
        c->scale = cmd->f1 > 0.5f ? cmd->f1 : 1.0f;
        struct wlr_output_state st;
        wlr_output_state_init(&st);
        wlr_output_state_set_enabled(&st, true);
        wlr_output_state_set_custom_mode(&st, c->width, c->height, c->fps * 1000);
        wlr_output_state_set_scale(&st, c->scale);
        wlr_output_commit_state(c->output, &st);
        wlr_output_state_finish(&st);
        break;
      }
      case CMD_RESIZE_WINDOW: {
        KagamiToplevel *t = find_toplevel(c, cmd->u1);
        if (t && t->xdg_toplevel) {
          wlr_xdg_toplevel_set_size(t->xdg_toplevel, (int32_t)cmd->u2, cmd->i1);
        }
        break;
      }
      case CMD_CLOSE_WINDOW: {
        KagamiToplevel *t = find_toplevel(c, cmd->u1);
        if (t && t->xdg_toplevel) {
          wlr_xdg_toplevel_send_close(t->xdg_toplevel);
        }
        break;
      }
      case CMD_FOCUS_WINDOW: {
        KagamiToplevel *t = find_toplevel(c, cmd->u1);
        if (t) {
          focus_toplevel(c, t);
        }
        break;
      }
      case CMD_REQUEST_FRAME:
        render_and_commit_output(c);
        break;
      default:
        break;
    }
    free(cmd);
  }
  return 0;
}

static void enqueue_cmd(KagamiCompositor *c, KagamiCmd *cmd) {
  if (!c || !cmd) return;
  cmd->next = NULL;
  pthread_mutex_lock(&c->cmd_lock);
  if (c->cmd_tail) {
    c->cmd_tail->next = cmd;
  } else {
    c->cmd_head = cmd;
  }
  c->cmd_tail = cmd;
  pthread_mutex_unlock(&c->cmd_lock);

  uint64_t one = 1;
  ssize_t ignored = write(c->cmd_efd, &one, sizeof(one));
  (void)ignored;
}

KagamiCompositor *kagami_comp_create(int width, int height, int fps, float scale, void *user_data,
                                     KagamiDmabufFrameCb on_dmabuf_frame,
                                     KagamiCursorShapeCb on_cursor_shape,
                                     KagamiWindowEventCb on_window_event) {
  wlr_log_init(WLR_ERROR, NULL);
  KagamiCompositor *c = calloc(1, sizeof(*c));
  if (!c) return NULL;
  c->width = width > 64 ? width : 1920;
  c->height = height > 64 ? height : 1080;
  c->fps = fps > 0 ? fps : 60;
  c->scale = scale > 0.5f ? scale : 1.0f;
  c->user_data = user_data;
  c->on_dmabuf_frame = on_dmabuf_frame;
  c->on_cursor_shape = on_cursor_shape;
  c->on_window_event = on_window_event;
  wl_list_init(&c->toplevels);
  pthread_mutex_init(&c->cmd_lock, NULL);

  c->cmd_efd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
  if (c->cmd_efd < 0) {
    free(c);
    return NULL;
  }

  c->display = wl_display_create();
  if (!c->display) goto fail;
  c->loop = wl_display_get_event_loop(c->display);

  c->backend = wlr_headless_backend_create(c->loop);
  if (!c->backend) goto fail;

  c->renderer = wlr_renderer_autocreate(c->backend);
  if (!c->renderer) goto fail;
  wlr_renderer_init_wl_display(c->renderer, c->display);

  c->allocator = wlr_allocator_autocreate(c->backend, c->renderer);
  if (!c->allocator) goto fail;

  wlr_compositor_create(c->display, 5, c->renderer);
  wlr_subcompositor_create(c->display);
  wlr_data_device_manager_create(c->display);

  c->scene = wlr_scene_create();
  c->output_layout = wlr_output_layout_create(c->display);
  c->scene_layout = wlr_scene_attach_output_layout(c->scene, c->output_layout);

  // Subtle dark slate backdrop for rootless GPU canvas
  float bg[4] = {0.07f, 0.08f, 0.11f, 1.0f};
  wlr_scene_rect_create(&c->scene->tree, 8192, 8192, bg);

  c->xdg_shell = wlr_xdg_shell_create(c->display, 3);
  c->new_xdg_toplevel.notify = handle_new_xdg_toplevel;
  wl_signal_add(&c->xdg_shell->events.new_toplevel, &c->new_xdg_toplevel);

  c->cursor_shape_mgr = wlr_cursor_shape_manager_v1_create(c->display, 1);
  if (c->cursor_shape_mgr) {
    c->request_cursor_shape.notify = handle_request_cursor_shape;
    wl_signal_add(&c->cursor_shape_mgr->events.request_set_shape, &c->request_cursor_shape);
  }

  c->seat = wlr_seat_create(c->display, "seat0");
  wlr_seat_set_capabilities(c->seat, WL_SEAT_CAPABILITY_POINTER | WL_SEAT_CAPABILITY_KEYBOARD);

  wlr_keyboard_init(&c->keyboard, &kagami_kbd_impl, "kagami-kbd");
  struct xkb_context *xkb_ctx = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
  if (xkb_ctx) {
    struct xkb_keymap *keymap =
        xkb_keymap_new_from_names(xkb_ctx, NULL, XKB_KEYMAP_COMPILE_NO_FLAGS);
    if (keymap) {
      wlr_keyboard_set_keymap(&c->keyboard, keymap);
      xkb_keymap_unref(keymap);
    }
    xkb_context_unref(xkb_ctx);
  }
  wlr_seat_set_keyboard(c->seat, &c->keyboard);

  if (!wlr_backend_start(c->backend)) goto fail;

  c->output = wlr_headless_add_output(c->backend, (unsigned int)c->width, (unsigned int)c->height);
  if (!c->output) goto fail;
  if (!wlr_output_init_render(c->output, c->allocator, c->renderer)) goto fail;

  struct wlr_output_layout_output *lo = wlr_output_layout_add_auto(c->output_layout, c->output);
  c->scene_output = wlr_scene_output_create(c->scene, c->output);
  wlr_scene_output_layout_add_output(c->scene_layout, lo, c->scene_output);

  c->output_frame.notify = handle_output_frame;
  wl_signal_add(&c->output->events.frame, &c->output_frame);
  c->output_commit.notify = handle_output_commit;
  wl_signal_add(&c->output->events.commit, &c->output_commit);

  struct wlr_output_state init_st;
  wlr_output_state_init(&init_st);
  wlr_output_state_set_enabled(&init_st, true);
  wlr_output_state_set_custom_mode(&init_st, c->width, c->height, c->fps * 1000);
  wlr_output_state_set_scale(&init_st, c->scale);
  wlr_output_commit_state(c->output, &init_st);
  wlr_output_state_finish(&init_st);

  const char *sock = wl_display_add_socket_auto(c->display);
  if (!sock) goto fail;
  snprintf(c->socket_name, sizeof(c->socket_name), "%s", sock);

  c->cmd_source =
      wl_event_loop_add_fd(c->loop, c->cmd_efd, WL_EVENT_READABLE, handle_cmd_eventfd, c);
  c->frame_timer = wl_event_loop_add_timer(c->loop, handle_frame_timer, c);
  wl_event_source_timer_update(c->frame_timer, 1000 / c->fps);

  return c;

fail:
  if (c->display) wl_display_destroy(c->display);
  if (c->cmd_efd >= 0) close(c->cmd_efd);
  pthread_mutex_destroy(&c->cmd_lock);
  free(c);
  return NULL;
}

const char *kagami_comp_socket_name(const KagamiCompositor *c) {
  return c ? c->socket_name : "";
}

void kagami_comp_run(KagamiCompositor *c) {
  if (!c || !c->display) return;
  wl_display_run(c->display);
}

void kagami_comp_stop(KagamiCompositor *c) {
  KagamiCmd *cmd = calloc(1, sizeof(*cmd));
  if (!cmd) return;
  cmd->kind = CMD_STOP;
  enqueue_cmd(c, cmd);
}

void kagami_comp_request_frame(KagamiCompositor *c) {
  KagamiCmd *cmd = calloc(1, sizeof(*cmd));
  if (!cmd) return;
  cmd->kind = CMD_REQUEST_FRAME;
  enqueue_cmd(c, cmd);
}

void kagami_comp_pointer_motion(KagamiCompositor *c, double x, double y) {
  KagamiCmd *cmd = calloc(1, sizeof(*cmd));
  if (!cmd) return;
  cmd->kind = CMD_POINTER_MOTION;
  cmd->d1 = x;
  cmd->d2 = y;
  enqueue_cmd(c, cmd);
}

void kagami_comp_pointer_button(KagamiCompositor *c, uint32_t button, int pressed) {
  KagamiCmd *cmd = calloc(1, sizeof(*cmd));
  if (!cmd) return;
  cmd->kind = CMD_POINTER_BUTTON;
  cmd->u1 = button;
  cmd->u2 = (uint32_t)(pressed != 0);
  enqueue_cmd(c, cmd);
}

void kagami_comp_pointer_axis(KagamiCompositor *c, double dx, double dy) {
  KagamiCmd *cmd = calloc(1, sizeof(*cmd));
  if (!cmd) return;
  cmd->kind = CMD_POINTER_AXIS;
  cmd->d1 = dx;
  cmd->d2 = dy;
  enqueue_cmd(c, cmd);
}

void kagami_comp_key(KagamiCompositor *c, uint32_t evdev_code, int pressed) {
  KagamiCmd *cmd = calloc(1, sizeof(*cmd));
  if (!cmd) return;
  cmd->kind = CMD_KEY;
  cmd->u1 = evdev_code;
  cmd->u2 = (uint32_t)(pressed != 0);
  enqueue_cmd(c, cmd);
}

void kagami_comp_resize_output(KagamiCompositor *c, uint32_t width, uint32_t height, float scale) {
  KagamiCmd *cmd = calloc(1, sizeof(*cmd));
  if (!cmd) return;
  cmd->kind = CMD_RESIZE_OUTPUT;
  cmd->u1 = width;
  cmd->u2 = height;
  cmd->f1 = scale;
  enqueue_cmd(c, cmd);
}

void kagami_comp_resize_window(KagamiCompositor *c, uint32_t window_id, uint32_t w, uint32_t h) {
  KagamiCmd *cmd = calloc(1, sizeof(*cmd));
  if (!cmd) return;
  cmd->kind = CMD_RESIZE_WINDOW;
  cmd->u1 = window_id;
  cmd->u2 = w;
  cmd->i1 = (int32_t)h;
  enqueue_cmd(c, cmd);
}

void kagami_comp_close_window(KagamiCompositor *c, uint32_t window_id) {
  KagamiCmd *cmd = calloc(1, sizeof(*cmd));
  if (!cmd) return;
  cmd->kind = CMD_CLOSE_WINDOW;
  cmd->u1 = window_id;
  enqueue_cmd(c, cmd);
}

void kagami_comp_focus_window(KagamiCompositor *c, uint32_t window_id) {
  KagamiCmd *cmd = calloc(1, sizeof(*cmd));
  if (!cmd) return;
  cmd->kind = CMD_FOCUS_WINDOW;
  cmd->u1 = window_id;
  enqueue_cmd(c, cmd);
}

void kagami_comp_destroy(KagamiCompositor *c) {
  if (!c) return;
  if (c->frame_timer) wl_event_source_remove(c->frame_timer);
  if (c->cmd_source) wl_event_source_remove(c->cmd_source);
  wl_list_remove(&c->output_frame.link);
  wl_list_remove(&c->output_commit.link);
  wl_list_remove(&c->new_xdg_toplevel.link);
  if (c->cursor_shape_mgr) {
    wl_list_remove(&c->request_cursor_shape.link);
  }
  wl_display_destroy_clients(c->display);
  wlr_backend_destroy(c->backend);
  wlr_allocator_destroy(c->allocator);
  wlr_renderer_destroy(c->renderer);
  wlr_scene_node_destroy(&c->scene->tree.node);
  wl_display_destroy(c->display);
  if (c->cmd_efd >= 0) close(c->cmd_efd);
  pthread_mutex_destroy(&c->cmd_lock);
  free(c);
}
