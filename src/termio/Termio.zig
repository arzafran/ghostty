//! Primary terminal IO ("termio") state. This maintains the terminal state,
//! pty, subprocess, etc. This is flexible enough to be used in environments
//! that don't have a pty and simply provides the input/output using raw
//! bytes.
pub const Termio = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const EnvMap = std.process.Environ.Map;
const posix = std.posix;
const termio = @import("../termio.zig");
const StreamHandler = @import("stream_handler.zig").StreamHandler;
const terminalpkg = @import("../terminal/main.zig");
const global = @import("../global.zig");
const xev = global.xev;
const renderer = @import("../renderer.zig");
const apprt = @import("../apprt.zig");
const internal_os = @import("../os/main.zig");
const windows = internal_os.windows;
const configpkg = @import("../config.zig");
const ProcessInfo = @import("../pty.zig").ProcessInfo;
const compat_file = @import("../lib/compat/file.zig");

const log = std.log.scoped(.io_exec);

/// Fork: receives every output chunk before it is parsed. The last argument
/// is the offset of the chunk's first byte in the surface's output.
pub const PtyTeeCallback = *const fn (?*anyopaque, [*]const u8, usize, u64) callconv(.c) void;

/// Fork: the most bytes of an unfinished escape sequence to keep for
/// `snapshotVt`. Longer ones are only large payloads such as images and
/// clipboard writes; no snapshot can be taken until they end.
const continuation_max_bytes = 64 * 1024;

/// Mutex state argument for queueMessage.
pub const MutexState = enum { locked, unlocked };

/// Allocator
alloc: Allocator,

/// This is the implementation responsible for io.
backend: termio.Backend,

/// The derived configuration for this termio implementation.
config: DerivedConfig,

/// The terminal emulator internal state. This is the abstract "terminal"
/// that manages input, grid updating, etc. and is renderer-agnostic. It
/// just stores internal state about a grid.
terminal: terminalpkg.Terminal,

/// The shared render state
renderer_state: *renderer.State,

/// A handle to wake up the renderer. This hints to the renderer that
/// a repaint should happen.
renderer_wakeup: xev.Async,

/// The mailbox for notifying the renderer of things.
renderer_mailbox: *renderer.Thread.Mailbox,

/// The mailbox for communicating with the surface.
surface_mailbox: apprt.surface.Mailbox,

/// The cached size info
size: renderer.Size,

/// The mailbox implementation to use.
mailbox: termio.Mailbox,

/// cmux fork: manual IO currently needs an inline write path on iOS because
/// the writer-thread async wakeup is not reliably firing in that environment.
/// Delete when upstream supports manual backend writes without this path.
manual_linefeed_mode: std.atomic.Value(bool) = .{ .raw = false },

/// cmux fork: optional tee callback that fires on every PTY-output byte
/// before the VT parser sees it. Embedders (cmux's mac sync server) use
/// this to broadcast raw bytes to a paired iPhone so the phone can feed
/// the same bytes through its own libghostty surface, producing an
/// identical grid by construction. Both fields are read on the IO read
/// thread; install once from `apprt.embedded` after surface create and
/// leave alone for the surface's lifetime.
pty_tee_cb: ?PtyTeeCallback = null,
pty_tee_userdata: ?*anyopaque = null,

/// Fork: how many output bytes `processOutput` has been given, whether or
/// not a tee was installed at the time. A chunk's offset is the value before
/// the chunk is added. The count starts at zero with each Termio and never
/// goes backwards.
///
/// This is atomic because an embedder can call `processOutput` while the
/// read thread is also in it (seeding a revived surface), and a lost update
/// would shift every later offset.
output_received: std.atomic.Value(u64) = .init(0),

/// Fork: how many output bytes the terminal reflects. Protected by the
/// renderer mutex. It trails `output_received` by the chunks that were teed
/// but not parsed yet.
output_parsed: u64 = 0,

/// Fork: the end offset of the furthest chunk that was parsed. Protected by
/// the renderer mutex. Chunks get their offsets before they take the mutex,
/// so with two threads in `processOutput` a later chunk can be parsed first.
/// Chunks never overlap, so this equals `output_parsed` exactly when no
/// earlier chunk is missing.
output_parsed_end: u64 = 0,

/// Fork: how many chunks are partly parsed. Protected by the renderer mutex.
/// Parsing releases that mutex when a mailbox is full, so another thread can
/// hold it while the terminal reflects only part of a chunk.
output_parsing: u32 = 0,

/// The stream parser. This parses the stream of escape codes and so on
/// from the child process and calls callbacks in the stream handler.
terminal_stream: StreamHandler.Stream,

/// Last time the cursor was reset. This is used to prevent message
/// flooding with cursor resets.
last_cursor_reset: ?std.Io.Timestamp = null,

/// State we have for thread enter. This may be null if we don't need
/// to keep track of any state or if its already been freed.
thread_enter_state: ?*ThreadEnterState = null,

/// The state we need to keep around only until we enter the IO
/// thread. Then we can throw it all away.
const ThreadEnterState = struct {
    arena: ArenaAllocator,

    /// Initial input to send to the subprocess after starting. This
    /// memory is freed once the subprocess start is attempted, even
    /// if it fails, because Exec only starts once.
    input: configpkg.io.RepeatableReadableIO,

    pub fn create(
        alloc: Allocator,
        config: *const configpkg.Config,
    ) !?*ThreadEnterState {
        // If we have no input then we have no thread enter state
        if (config.input.list.items.len == 0) return null;

        // Create our arena allocator
        var arena = ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const arena_alloc = arena.allocator();

        // Allocate our ThreadEnterState
        const ptr = try arena_alloc.create(ThreadEnterState);

        // Copy the input from the config
        const input = try config.input.cloneParsed(arena_alloc);

        // Return the initialized state
        ptr.* = .{
            .arena = arena,
            .input = input,
        };
        return ptr;
    }

    pub fn destroy(self: *ThreadEnterState) void {
        self.arena.deinit();
    }

    /// Prepare the inputs for use. Allocations happen on the arena.
    pub fn prepareInput(
        self: *ThreadEnterState,
    ) (Allocator.Error || error{InputNotFound})![]const Input {
        const alloc = self.arena.allocator();

        var inputs: std.ArrayList(Input) = try .initCapacity(
            alloc,
            self.input.list.items.len,
        );
        errdefer for (inputs.items) |item| item.deinit();

        for (self.input.list.items) |item| {
            inputs.appendAssumeCapacity(switch (item) {
                .raw => |v| .{ .string = v },
                .path => |path| file: {
                    const f = std.Io.Dir.cwd().openFile(
                        global.io(),
                        path,
                        .{},
                    ) catch |err| {
                        log.warn("failed to open input file={s} err={}", .{
                            path,
                            err,
                        });
                        return error.InputNotFound;
                    };

                    break :file .{ .file = f };
                },
            });
        }

        return inputs.items;
    }

    const Input = union(enum) {
        string: []const u8,
        file: std.Io.File,

        fn deinit(self: Input) void {
            switch (self) {
                .string => {},
                .file => |f| f.close(global.io()),
            }
        }
    };
};

/// The configuration for this IO that is derived from the main
/// configuration. This must be exported so that we don't need to
/// pass around Config pointers which makes memory management a pain.
/// Convert the vt-xt-checksum-extension config, whose values are named for
/// what they turn on, to the XTCHECKSUM bits, which turn things off.
fn xtChecksumFlags(
    ext: configpkg.Config.XtChecksumExtension,
) terminalpkg.xt_checksum.Flags {
    return .{
        .positive = !ext.negate,
        .no_attributes = !ext.attributes,
        .no_trim = !ext.trim,
        .undrawn = ext.undrawn,
        .full = ext.full,
    };
}

pub const DerivedConfig = struct {
    arena: ArenaAllocator,

    palette: terminalpkg.color.Palette,
    image_storage_limit: usize,
    cursor_style: terminalpkg.CursorStyle,
    cursor_blink: ?bool,
    cursor_color: ?configpkg.Config.TerminalColor,
    foreground: configpkg.Config.Color,
    background: configpkg.Config.Color,
    osc_color_report_format: configpkg.Config.OSCColorReportFormat,
    clipboard_write: configpkg.ClipboardAccess,
    clipboard_write_limit: usize,
    enquiry_response: []const u8,
    xt_checksum_report: bool,
    xt_checksum_extension: terminalpkg.xt_checksum.Flags,
    conditional_state: configpkg.ConditionalState,

    pub fn init(
        alloc_gpa: Allocator,
        config: *const configpkg.Config,
    ) !DerivedConfig {
        var arena = ArenaAllocator.init(alloc_gpa);
        errdefer arena.deinit();
        const alloc = arena.allocator();

        const palette: terminalpkg.color.Palette = palette: {
            if (config.@"palette-generate") generate: {
                if (config.palette.mask.findFirstSet() == null) {
                    // If the user didn't set any values manually, then
                    // we're using the default palette and we don't need
                    // to apply the generation code to it.
                    break :generate;
                }

                break :palette terminalpkg.color.generate256Color(config.palette.value, config.palette.mask, config.background.toTerminalRGB(), config.foreground.toTerminalRGB(), config.@"palette-harmonious");
            }

            break :palette config.palette.value;
        };

        return .{
            .palette = palette,
            .image_storage_limit = config.@"image-storage-limit",
            .cursor_style = config.@"cursor-style",
            .cursor_blink = config.@"cursor-style-blink",
            .cursor_color = config.@"cursor-color",
            .foreground = config.foreground,
            .background = config.background,
            .osc_color_report_format = config.@"osc-color-report-format",
            .clipboard_write = config.@"clipboard-write",
            .clipboard_write_limit = config.@"clipboard-write-limit-bytes".value,
            .enquiry_response = try alloc.dupe(u8, config.@"enquiry-response"),
            .xt_checksum_report = config.@"vt-xt-checksum-report",
            .xt_checksum_extension = xtChecksumFlags(config.@"vt-xt-checksum-extension"),
            .conditional_state = config._conditional_state,

            // This has to be last so that we copy AFTER the arena allocations
            // above happen (Zig assigns in order).
            .arena = arena,
        };
    }

    pub fn deinit(self: *DerivedConfig) void {
        self.arena.deinit();
    }
};

/// Initialize the termio state.
///
/// This will also start the child process if the termio is configured
/// to run a child process.
pub fn init(self: *Termio, alloc: Allocator, opts: termio.Options) !void {
    // The default terminal modes based on our config.
    const default_modes: terminalpkg.ModePacked = modes: {
        var modes: terminalpkg.ModePacked = .{};

        // Setup our initial grapheme cluster support if enabled. We use a
        // switch to ensure we get a compiler error if more cases are added.
        switch (opts.full_config.@"grapheme-width-method") {
            .unicode => modes.grapheme_cluster = true,
            .legacy => {},
        }

        // Set default cursor blink settings
        modes.cursor_blinking = opts.config.cursor_blink orelse true;

        break :modes modes;
    };

    // Create our terminal
    var term = try terminalpkg.Terminal.init(global.io(), alloc, opts: {
        const grid_size = opts.size.grid();
        break :opts .{
            .cols = grid_size.columns,
            .rows = grid_size.rows,
            .max_scrollback_bytes = opts.full_config.@"scrollback-limit-bytes".optional(),
            .max_scrollback_lines = opts.full_config.@"scrollback-limit-lines".optional(),
            .default_modes = default_modes,
            .default_cursor_style = opts.config.cursor_style,
            .default_cursor_blink = opts.config.cursor_blink,
            .default_xt_checksum = opts.config.xt_checksum_extension,
            .colors = .{
                .background = .init(opts.config.background.toTerminalRGB()),
                .foreground = .init(opts.config.foreground.toTerminalRGB()),
                .cursor = cursor: {
                    const color = opts.config.cursor_color orelse break :cursor .unset;
                    const rgb = color.toTerminalRGB() orelse break :cursor .unset;
                    break :cursor .init(rgb);
                },
                .palette = .default,
            },
            .kitty_image_storage_limit = opts.config.image_storage_limit,
            .kitty_image_loading_limits = .allWithTempDir(global.tmpDirPath()),
        };
    });
    errdefer term.deinit(alloc);

    // The default palette may be an allocator-owned copy, so it is set
    // once the terminal owns its memory and can release it on deinit.
    try term.colors.palette.changeDefault(alloc, opts.config.palette);

    // Setup our terminal size in pixels for certain requests.
    term.width_px = term.cols * opts.size.cell.width;
    term.height_px = term.rows * opts.size.cell.height;

    // Setup our backend.
    var backend = opts.backend;
    backend.initTerminal(&term);

    // Create our stream handler. This points to memory in self so it
    // isn't safe to use until self.* is set.
    const handler: StreamHandler = .{
        .alloc = alloc,
        .termio_mailbox = &self.mailbox,
        .surface_mailbox = opts.surface_mailbox,
        .renderer_state = opts.renderer_state,
        .renderer_wakeup = opts.renderer_wakeup,
        .renderer_mailbox = opts.renderer_mailbox,
        .size = &self.size,
        .terminal = &self.terminal,
        .osc_color_report_format = opts.config.osc_color_report_format,
        .clipboard_write = opts.config.clipboard_write,
        .clipboard_write_limit = opts.config.clipboard_write_limit,
        .enquiry_response = opts.config.enquiry_response,
        .xt_checksum_report = opts.config.xt_checksum_report,
    };

    const thread_enter_state = try ThreadEnterState.create(
        alloc,
        opts.full_config,
    );

    self.* = .{
        .alloc = alloc,
        .terminal = term,
        .config = opts.config,
        .renderer_state = opts.renderer_state,
        .renderer_wakeup = opts.renderer_wakeup,
        .renderer_mailbox = opts.renderer_mailbox,
        .surface_mailbox = opts.surface_mailbox,
        .size = opts.size,
        .backend = backend,
        .mailbox = opts.mailbox,
        .terminal_stream = initStream(alloc, handler),
        .thread_enter_state = thread_enter_state,
    };
}

fn initStream(alloc: Allocator, handler: StreamHandler) StreamHandler.Stream {
    return .init(.{
        .allocator = alloc,
        .handler = handler,
        .continuation_max_bytes = continuation_max_bytes,
    });
}

pub fn deinit(self: *Termio) void {
    self.backend.deinit();
    self.terminal.deinit(self.alloc);
    self.config.deinit();
    self.mailbox.deinit(self.alloc);

    // Clear any StreamHandler state
    self.terminal_stream.deinit();

    // Clear any initial state if we have it
    if (self.thread_enter_state) |v| v.destroy();
}

pub fn threadEnter(
    self: *Termio,
    thread: *termio.Thread,
    data: *ThreadData,
) !void {
    // Always free our thread enter state when we're done.
    defer if (self.thread_enter_state) |v| {
        v.destroy();
        self.thread_enter_state = null;
    };

    // If we have thread enter state then we're going to validate
    // and set that all up now so that we can error before we actually
    // start the command and pty.
    const inputs: ?[]const ThreadEnterState.Input = if (self.thread_enter_state) |v|
        try v.prepareInput()
    else
        null;
    defer if (inputs) |items| {
        for (items) |input| input.deinit();
    };

    data.* = .{
        .alloc = self.alloc,
        .loop = &thread.loop,
        .renderer_state = self.renderer_state,
        .surface_mailbox = self.surface_mailbox,
        .mailbox = &self.mailbox,
        .backend = undefined, // Backend must replace this on threadEnter
    };

    // Setup our backend
    try self.backend.threadEnter(self.alloc, self, data);
    errdefer self.backend.threadExit(data);

    // If we have inputs, then queue them all up.
    for (inputs orelse &.{}) |input| switch (input) {
        .string => |v| self.queueWrite(data, v, false) catch |err| {
            log.warn("failed to queue input string err={}", .{err});
            return error.InputFailed;
        },
        .file => |f| {
            const contents = compat_file.readToEndAlloc(
                f,
                self.alloc,
                10 * 1024 * 1024, // 10 MiB max
            ) catch |err| {
                log.warn("failed to read input file err={}", .{err});
                return error.InputFailed;
            };
            defer self.alloc.free(contents);

            self.queueWrite(data, contents, false) catch |err| {
                log.warn("failed to queue input file err={}", .{err});
                return error.InputFailed;
            };
        },
    };
}

pub fn threadExit(self: *Termio, data: *ThreadData) void {
    self.backend.threadExit(data);
}

/// Send a message to the mailbox. Depending on the mailbox type in use
/// this may process now or it may just enqueue and process later.
///
/// This will also notify the mailbox thread to process the message. If
/// you're sending a lot of messages, it may be more efficient to use
/// the mailbox directly and then call notify separately.
pub fn queueMessage(
    self: *Termio,
    msg: termio.Message,
    mutex: MutexState,
) void {
    switch (self.backend) {
        .manual => {
            self.queueMessageManual(msg);
            return;
        },
        .exec => {},
    }

    self.mailbox.send(msg, switch (mutex) {
        .locked => self.renderer_state.mutex,
        .unlocked => null,
    });
    self.mailbox.notify();
}

fn queueMessageManual(self: *Termio, msg: termio.Message) void {
    var td: ThreadData = .{
        .alloc = self.alloc,
        .loop = undefined,
        .renderer_state = self.renderer_state,
        .surface_mailbox = self.surface_mailbox,
        .backend = .{ .manual = .{} },
        .mailbox = &self.mailbox,
    };

    switch (msg) {
        .color_scheme_report => |v| self.colorSchemeReport(&td, v.force) catch |err| {
            log.warn("manual inline color_scheme_report failed err={}", .{err});
        },
        .visibility_report => |v| self.visibilityReport(&td, v.visible, v.force) catch |err| {
            log.warn("manual inline visibility_report failed err={}", .{err});
        },
        .crash => @panic("crash request, crashing intentionally"),
        .change_config => |config| {
            defer config.alloc.destroy(config.ptr);
            self.changeConfig(&td, config.ptr) catch |err| {
                log.warn("manual inline change_config failed err={}", .{err});
            };
        },
        .inspector => {},
        .resize => |v| self.resize(&td, v) catch |err| {
            log.warn("manual inline resize failed err={}", .{err});
        },
        .size_report => |v| self.sizeReport(&td, v) catch |err| {
            log.warn("manual inline size_report failed err={}", .{err});
        },
        .clear_screen => |v| self.clearScreen(&td, v.history) catch |err| {
            log.warn("manual inline clear_screen failed err={}", .{err});
        },
        .scroll_viewport => |v| self.scrollViewport(v),
        .selection_scroll => {},
        .jump_to_prompt => |v| self.jumpToPrompt(v) catch |err| {
            log.warn("manual inline jump_to_prompt failed err={}", .{err});
        },
        .kitty_clipboard_grant_read => |v| {
            defer v.alloc.free(v.pw);
            self.kittyClipboardGrant(v.pw, .read) catch |err| {
                log.warn("manual inline kitty_clipboard_grant_read failed err={}", .{err});
            };
        },
        .kitty_clipboard_grant_write => |v| {
            defer v.alloc.free(v.pw);
            self.kittyClipboardGrant(v.pw, .write) catch |err| {
                log.warn("manual inline kitty_clipboard_grant_write failed err={}", .{err});
            };
        },
        .start_synchronized_output => {},
        .linefeed_mode => |v| self.manual_linefeed_mode.store(v, .monotonic),
        .focused => |v| self.focusGained(&td, v) catch |err| {
            log.warn("manual inline focused failed err={}", .{err});
        },
        .write_small => |v| self.queueWriteManual(
            &td,
            v.data[0..v.len],
        ) catch |err| {
            log.warn("manual inline write_small failed err={}", .{err});
        },
        .write_stable => |v| self.queueWriteManual(&td, v) catch |err| {
            log.warn("manual inline write_stable failed err={}", .{err});
        },
        .write_alloc => |v| {
            defer v.alloc.free(v.data);
            self.queueWriteManual(&td, v.data) catch |err| {
                log.warn("manual inline write_alloc failed err={}", .{err});
            };
        },
    }

    self.renderer_wakeup.notify() catch |err| {
        log.warn("manual inline renderer wakeup failed err={}", .{err});
    };
}

fn queueWriteManual(
    self: *Termio,
    td: *ThreadData,
    data: []const u8,
) !void {
    const linefeed = self.manual_linefeed_mode.load(.monotonic);
    switch (self.backend) {
        .manual => |*manual| try manual.queueWrite(self.alloc, td, data, linefeed),
        .exec => unreachable,
    }
}

/// Queue a write directly to the pty.
///
/// If you're using termio.Thread, this must ONLY be called from the
/// mailbox thread. If you're not on the thread, use queueMessage with
/// mailbox messages instead.
///
/// If you're not using termio.Thread, this is not threadsafe.
pub inline fn queueWrite(
    self: *Termio,
    td: *ThreadData,
    data: []const u8,
    linefeed: bool,
) !void {
    try self.backend.queueWrite(self.alloc, td, data, linefeed);
}

/// Update the configuration.
pub fn changeConfig(self: *Termio, td: *ThreadData, config: *DerivedConfig) !void {
    // The remainder of this function is modifying terminal state or
    // the read thread data, all of which requires holding the renderer
    // state lock.
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    // Deinit our old config. We do this in the lock because the
    // stream handler may be referencing the old config (i.e. enquiry resp)
    self.config.deinit();
    self.config = config.*;

    // Update our stream handler. The stream handler uses the same
    // renderer mutex so this is safe to do despite being executed
    // from another thread.
    self.terminal_stream.handler.changeConfig(&self.config);
    td.backend.changeConfig(&self.config);

    // Update the configuration that we know about.
    //
    // Specific things we don't update:
    //   - command, working-directory: we never restart the underlying
    //   process so we don't care or need to know about these.

    // Update the default palette. A config change must not fail here, so
    // if we can't allocate the copy of the configured palette we fall back
    // to the built-in default, which never allocates.
    self.terminal.colors.palette.changeDefault(
        self.alloc,
        config.palette,
    ) catch |err| {
        log.warn("error changing default palette, using built-in default err={}", .{err});
        self.terminal.colors.palette.resetDefault(self.alloc);
    };
    self.terminal.flags.dirty.palette = true;

    // Update all our other colors
    self.terminal.colors.background.default = config.background.toTerminalRGB();
    self.terminal.colors.foreground.default = config.foreground.toTerminalRGB();
    self.terminal.colors.cursor.default = cursor: {
        const color = config.cursor_color orelse break :cursor null;
        break :cursor color.toTerminalRGB() orelse break :cursor null;
    };

    // Set the image limits
    self.terminal.setKittyGraphicsSizeLimit(self.alloc, config.image_storage_limit);
    self.terminal.setKittyGraphicsLoadingLimits(.allWithTempDir(global.tmpDirPath()));

    // The config could have changed any of our colors so update mode 2031.
    // This is written directly rather than queued as a color_scheme_report
    // message because we're on the io thread, the only reader of our
    // mailbox: if the mailbox were full, queueing would wait forever.
    self.colorSchemeReportLocked(td, false) catch |err| {
        log.warn("error sending color scheme report err={}", .{err});
    };
}

/// Resize the terminal.
pub fn resize(
    self: *Termio,
    td: *ThreadData,
    size: renderer.Size,
) !void {
    self.size = size;
    const grid_size = size.grid();

    // Enter the critical area that we want to keep small
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        // Resizing the pty can immediately wake the shell with SIGWINCH.
        // Hold the same lock used by processOutput before notifying it, so
        // its redraw cannot be parsed against the old terminal dimensions.
        try self.backend.resize(grid_size, size.terminal());

        // Update the size of our terminal state
        try self.terminal.resize(
            self.alloc,
            .{
                .cols = grid_size.columns,
                .rows = grid_size.rows,
                .cell_size_px = .{
                    .width = self.size.cell.width,
                    .height = self.size.cell.height,
                },
            },
        );

        // If we have size reporting enabled we need to send a report.
        if (self.terminal.modes.get(.in_band_size_reports)) {
            try self.sizeReportLocked(td, .mode_2048);
        }
    }

    // Mail the renderer so that it can update the GPU and re-render.
    //
    // cmux iOS fork: on iOS there is no draining renderer-thread vsync loop;
    // `render_now` is the renderer mailbox's only drainer and runs on the SAME
    // serial dispatch queue that runs this resize (iOS uses the `.manual` termio
    // backend, so `Termio.resize` executes inline on that queue). A `.forever`
    // push here therefore wedges the queue permanently whenever the mailbox is
    // full: the `render_now` queued behind it can never run to drain it.
    // Invariant: nothing reachable from the iOS render serial queue may block
    // unboundedly on a resource that only `render_now` drains.
    //
    // Dropping the `.resize` message on a full mailbox is lossless on iOS: the
    // grid size was already applied inline above (and is re-asserted by
    // `applyPendingResizeIfNeeded` before each `render_now`), `drawFrame`
    // re-derives the screen pixel size from the CAMetalLayer every frame, and
    // the only renderer state this message carries (`setScreenSize` applies just
    // `size.padding`) is INVARIANT across resizes on iOS (padding balance is off,
    // so padding does not depend on surface size): a dropped resize keeps the
    // renderer's padding == the new padding. So an instant push that drops on
    // full re-derives identically on the next draw.
    // macOS keeps the proven wake+forever path (its renderer thread is a real
    // draining loop).
    if (comptime builtin.os.tag == .ios) {
        _ = self.renderer_mailbox.push(global.io(), .{ .resize = size }, .{ .instant = {} });
    } else {
        _ = self.renderer_mailbox.push(global.io(), .{ .resize = size }, .{ .forever = {} });
    }
    self.renderer_wakeup.notify() catch {};
}

/// Make a size report.
pub fn sizeReport(self: *Termio, td: *ThreadData, style: termio.Message.SizeReport) !void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    try self.sizeReportLocked(td, style);
}

fn sizeReportLocked(self: *Termio, td: *ThreadData, style: termio.Message.SizeReport) !void {
    const grid_size = self.size.grid();
    const report_size: terminalpkg.size_report.Size = .{
        .rows = grid_size.rows,
        .columns = grid_size.columns,
        .cell_width = self.size.cell.width,
        .cell_height = self.size.cell.height,
    };

    // 1024 bytes should be enough for size report since report
    // in columns and pixels.
    var buf: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try terminalpkg.size_report.encode(
        &writer,
        style,
        report_size,
    );

    try self.queueWrite(td, writer.buffered(), false);
}

/// Reset the synchronized output mode. This is usually called by timer
/// expiration from the termio thread.
pub fn resetSynchronizedOutput(self: *Termio) void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    self.terminal.modes.set(.synchronized_output, false);
    self.renderer_wakeup.notify() catch {};
}

/// Clear the screen.
pub fn clearScreen(self: *Termio, td: *ThreadData, history: bool) !void {
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        // If we're on the alternate screen, we do not clear. Since this is an
        // emulator-level screen clear, this messes up the running programs
        // knowledge of where the cursor is and causes rendering issues. So,
        // for alt screen, we do nothing.
        if (self.terminal.screens.active_key == .alternate) return;

        // Clear our selection
        self.terminal.screens.active.clearSelection();

        // If we're not at a prompt, we just delete above the cursor.
        if (!self.terminal.cursorIsAtPrompt()) {
            // Clear our scrollback
            if (history) self.terminal.eraseDisplay(.scrollback, false);

            if (self.terminal.screens.active.cursor.y > 0) {
                self.terminal.screens.active.eraseActive(
                    self.terminal.screens.active.cursor.y - 1,
                );
            }

            // Clear all Kitty graphics state for this screen. This copies
            // Kitty's behavior when Cmd+K deletes all Kitty graphics. I
            // didn't spend time researching whether it only deletes Kitty
            // graphics that are placed above the cursor or if it deletes
            // all of them. We delete all of them for now but if this behavior
            // isn't fully correct we should fix this later.
            self.terminal.screens.active.kitty_images.delete(
                self.terminal.io(),
                self.terminal.screens.active.alloc,
                &self.terminal,
                .{ .all = true },
            );

            return;
        }

        // At a prompt, we want to first fully clear the screen, and then after
        // send a FF (0x0C) to the shell so that it can repaint the screen.
        //
        // Here a complete erase scrolls the screen into the scrollback
        // rather than erasing it (see Terminal.eraseDisplay), so the
        // scrollback must be erased after the screen. Erasing it first
        // would leave the screen behind in the scrollback.
        self.terminal.eraseDisplay(.complete, false);
        if (history) self.terminal.eraseDisplay(.scrollback, false);
    }

    // If we reached here it means we're at a prompt, so we send a form-feed.
    try self.queueWrite(td, &[_]u8{0x0C}, false);
}

/// Scroll the viewport
pub fn scrollViewport(
    self: *Termio,
    scroll: terminalpkg.Terminal.ScrollViewport,
) void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    self.terminal.scrollViewport(scroll);
}

/// Jump the viewport to the prompt.
pub fn jumpToPrompt(self: *Termio, delta: isize) !void {
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());
        self.terminal.screens.active.scroll(.{ .delta_prompt = delta });
    }

    try self.renderer_wakeup.notify();
}

/// Called when focus is gained or lost (when focus events are enabled)
pub fn focusGained(self: *Termio, td: *ThreadData, focused: bool) !void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    const focus_event = self.renderer_state.terminal.modes.get(.focus_event);
    self.renderer_state.mutex.unlock(global.io());

    // If we have focus events enabled, we send the focus event.
    if (focus_event) {
        var buf: [terminalpkg.focus.max_encode_size]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        terminalpkg.focus.encode(&writer, if (focused) .gained else .lost) catch |err| {
            log.err("error encoding focus event err={}", .{err});
            return;
        };
        try self.queueWrite(td, writer.buffered(), false);
    }

    // We always notify our backend of focus changes.
    try self.backend.focusGained(td, focused);
}

/// Process output from the pty. This is the manual API that users can
/// call with pty data but it is also called by the read thread when using
/// an exec subprocess.
pub fn processOutput(self: *Termio, buf: []const u8) void {
    // cmux fork: tee raw PTY bytes BEFORE locking the renderer mutex or
    // touching terminal state. The tee callback is expected to be cheap
    // (typically a memcpy into a ring buffer + a wakeup). It runs on the
    // read thread; the embedder owns thread safety for any cross-thread
    // hand-off. Tee fires for every byte the read thread produces,
    // regardless of mode.
    const offset = self.output_received.fetchAdd(buf.len, .monotonic);
    if (self.pty_tee_cb) |cb| cb(self.pty_tee_userdata, buf.ptr, buf.len, offset);

    // We are modifying terminal state from here on out and we need
    // the lock to grab our read data.
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    self.output_parsing += 1;
    defer self.output_parsing -= 1;
    self.processOutputLocked(buf);
    self.output_parsed += buf.len;
    self.output_parsed_end = @max(self.output_parsed_end, offset + buf.len);
}

/// Fork: the terminal as VT bytes, with the position in the output it
/// reflects.
pub const VtSnapshot = struct {
    /// Owned by the caller, allocated with the allocator given to
    /// `snapshotVt`.
    vt: []u8,

    /// The offset of the first output byte the snapshot does not reflect, in
    /// the same count the tee callback reports.
    offset: u64,

    /// The grid the bytes are laid out for.
    cols: terminalpkg.size.CellCountInt,
    rows: terminalpkg.size.CellCountInt,
};

pub const SnapshotVtError = Allocator.Error || error{
    /// A chunk is partly parsed, or was overtaken by a later one, so no
    /// offset describes the screen. The caller must not wait for it: the
    /// parser can be waiting for the caller's own thread to drain the app
    /// mailbox.
    ChunkInProgress,

    /// The output so far ends inside an escape sequence too long to keep.
    SequenceTooLong,
};

/// Fork: format the active screen and at most `scrollback_rows` rows above it
/// so that a new terminal of the same size, with stock settings, reaches the
/// same state by parsing the result and then the output from
/// `VtSnapshot.offset` on.
///
/// Must be called without the renderer mutex held. A chunk that was teed but
/// is waiting for the mutex is not part of the result, and `offset` says so.
pub fn snapshotVt(
    self: *Termio,
    alloc: Allocator,
    scrollback_rows: usize,
) SnapshotVtError!VtSnapshot {
    var builder: std.Io.Writer.Allocating = .init(alloc);
    defer builder.deinit();

    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    if (self.output_parsing > 0 or
        self.output_parsed != self.output_parsed_end) return error.ChunkInProgress;

    formatVtSnapshot(
        &self.terminal,
        scrollback_rows,
        &builder.writer,
    ) catch return error.OutOfMemory;

    // The output can end inside an escape sequence or a UTF-8 codepoint.
    // Those bytes are parsed but left no mark on the screen, so a receiver
    // needs them to make sense of the bytes at `offset`.
    self.terminal_stream.writeContinuation(&builder.writer) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.ContinuationUnavailable => return error.SequenceTooLong,
        error.ContinuationDisabled => unreachable,
    };

    return .{
        .vt = try builder.toOwnedSlice(),
        .offset = self.output_parsed,
        .cols = self.terminal.cols,
        .rows = self.terminal.rows,
    };
}

fn formatVtSnapshot(
    t: *const terminalpkg.Terminal,
    scrollback_rows: usize,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    // The formatter writes the modes before the contents, and only those that
    // differ from this terminal's defaults. The receiver has stock defaults,
    // so compare with those. The contents need wraparound on, to rebuild
    // wrapped lines, and insert off, so those two follow the contents. The
    // copy is shallow and only read.
    var view = t.*;
    view.modes.default = .{};
    view.modes.set(.wraparound, true);
    view.modes.set(.insert, false);

    const pages = &t.screens.active.pages;
    const top = pages.getTopLeft(.active);
    var formatter: terminalpkg.formatter.TerminalFormatter = .init(&view, .{
        .emit = .vt,
        // Wrapped rows are written as one line, so that they wrap again.
        .unwrap = true,
        // Blank rows at the end are part of the layout.
        .trim = false,
        .foreground = t.colors.foreground.get(),
        .background = t.colors.background.get(),
    });
    formatter.extra = .all;
    formatter.content = .{ .selection = .init(
        top.up(scrollback_rows) orelse pages.getTopLeft(.screen),
        pages.getBottomRight(.active).?,
        false,
    ) };
    try formatter.format(writer);

    if (!t.modes.get(.wraparound)) try writer.writeAll("\x1b[?7l");
    if (t.modes.get(.insert)) try writer.writeAll("\x1b[4h");
}

/// Process output from readdata but the lock is already held.
fn processOutputLocked(self: *Termio, buf: []const u8) void {
    // Schedule a render. We can call this first because we have the lock.
    self.terminal_stream.handler.queueRender() catch unreachable;

    // Whenever a character is typed, we ensure the cursor is in the
    // non-blink state so it is rendered if visible. If we're under
    // HEAVY read load, we don't want to send a ton of these so we
    // use a timer under the covers
    const now = std.Io.Timestamp.now(global.io(), .awake);
    cursor_reset: {
        if (self.last_cursor_reset) |last| {
            if (last.durationTo(now).toMilliseconds() <= 500) {
                break :cursor_reset;
            }
        }

        self.last_cursor_reset = now;
        _ = self.renderer_mailbox.push(global.io(), .{
            .reset_cursor_blink = {},
        }, .{ .instant = {} });
    }

    // If we have an inspector, we enter SLOW MODE because we need to
    // process a byte at a time alternating between the inspector handler
    // and the termio handler. This is very slow compared to our optimizations
    // below but at least users only pay for it if they're using the inspector.
    if (self.renderer_state.inspector) |insp| {
        for (buf, 0..) |byte, i| {
            insp.recordPtyRead(
                self.alloc,
                &self.terminal,
                buf[i .. i + 1],
            ) catch |err| {
                log.err("error recording pty read in inspector err={}", .{err});
            };

            self.terminal_stream.next(byte);
        }
    } else {
        self.terminal_stream.nextSlice(buf);
    }

    // If our stream handling caused messages to be sent to the mailbox
    // thread, then we need to wake it up so that it processes them.
    if (self.terminal_stream.handler.termio_messaged) {
        self.terminal_stream.handler.termio_messaged = false;
        self.mailbox.notify();
    }
}

/// Sends a DSR response for the current color scheme to the pty.
/// Record a Kitty clipboard protocol session grant so future requests
/// carrying the password skip the permission prompt.
pub fn kittyClipboardGrant(
    self: *Termio,
    pw: []const u8,
    dir: terminalpkg.kitty.clipboard.Grants.Direction,
) error{OutOfMemory}!void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    try self.terminal_stream.handler.kittyClipboardGrant(pw, dir);
}

pub fn colorSchemeReport(self: *Termio, td: *ThreadData, force: bool) !void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    try self.colorSchemeReportLocked(td, force);
}

pub fn colorSchemeReportLocked(self: *Termio, td: *ThreadData, force: bool) !void {
    if (!force and !self.renderer_state.terminal.modes.get(.report_color_scheme)) {
        return;
    }
    const scheme: terminalpkg.device_status.ColorScheme = switch (self.config.conditional_state.theme) {
        .light => .light,
        .dark => .dark,
    };

    var buf: [terminalpkg.device_status.max_color_scheme_report_encode_size]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try terminalpkg.device_status.encodeColorSchemeReport(&writer, scheme);
    try self.queueWrite(td, writer.buffered(), false);
}

/// Sends a visibility report to the pty. Unforced reports are only sent while
/// DEC mode 2033 is enabled.
pub fn visibilityReport(
    self: *Termio,
    td: *ThreadData,
    visible: bool,
    force: bool,
) !void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    if (!force and !self.renderer_state.terminal.modes.get(.report_visibility)) {
        return;
    }

    var buf: [terminalpkg.device_status.max_visibility_report_encode_size]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try terminalpkg.device_status.encodeVisibilityReport(
        &writer,
        if (visible) .potentially_visible else .not_visible,
    );
    try self.queueWrite(td, writer.buffered(), false);
}

/// ThreadData is the data created and stored in the termio thread
/// when the thread is started and destroyed when the thread is
/// stopped.
///
/// All of the fields in this struct should only be read/written by
/// the termio thread. As such, a lock is not necessary.
pub const ThreadData = struct {
    /// Allocator used for the event data
    alloc: Allocator,

    /// The event loop associated with this thread. This is owned by
    /// the Thread but we have a pointer so we can queue new work to it.
    loop: *xev.Loop,

    /// The shared render state
    renderer_state: *renderer.State,

    /// Mailboxes for different threads
    surface_mailbox: apprt.surface.Mailbox,

    /// Data associated with the backend implementation (i.e. pty/exec state)
    backend: termio.backend.ThreadData,
    mailbox: *termio.Mailbox,

    pub fn deinit(self: *ThreadData) void {
        self.backend.deinit(self.alloc);
        self.* = undefined;
    }
};

/// Get information about the process(es) attached to the backend. Returns
/// `null` if there was an error getting the information or the information is
/// not available on a particular platform.
pub fn getProcessInfo(self: *Termio, comptime info: ProcessInfo) ?ProcessInfo.Type(info) {
    return self.backend.getProcessInfo(info);
}

/// A Termio with no child process, for tests that feed it output. It is built
/// by hand because `init` reads global state that tests do not have.
const TestTermio = struct {
    mutex: std.Io.Mutex,
    renderer_state: renderer.State,
    renderer_wakeup: xev.Async,
    renderer_mailbox: *renderer.Thread.Mailbox,
    io: Termio,

    /// Initialized in place, because Termio keeps pointers into itself.
    fn init(self: *TestTermio, alloc: Allocator) !void {
        self.mutex = .init;
        self.renderer_state = .{ .mutex = &self.mutex, .terminal = &self.io.terminal };
        self.renderer_wakeup = try .init();
        errdefer self.renderer_wakeup.deinit();
        self.renderer_mailbox = try .create(alloc);
        errdefer self.renderer_mailbox.destroy(alloc);

        var mailbox: termio.Mailbox = try .initSPSC(alloc);
        errdefer mailbox.deinit(alloc);
        const terminal: terminalpkg.Terminal = try .init(global.io(), alloc, .{
            .cols = 20,
            .rows = 5,
            .default_modes = .{ .grapheme_cluster = true },
        });

        self.io = .{
            .alloc = alloc,
            .terminal = terminal,
            .backend = .{ .manual = .{ .write_cb = null, .write_userdata = null } },
            .config = undefined,
            .renderer_state = &self.renderer_state,
            .renderer_wakeup = self.renderer_wakeup,
            .renderer_mailbox = self.renderer_mailbox,
            // Only used by sequences that report to the app, such as titles.
            .surface_mailbox = undefined,
            .size = undefined,
            .mailbox = mailbox,
            .terminal_stream = initStream(alloc, .{
                .alloc = alloc,
                .termio_mailbox = &self.io.mailbox,
                .surface_mailbox = undefined,
                .renderer_state = &self.renderer_state,
                .renderer_wakeup = self.renderer_wakeup,
                .renderer_mailbox = self.renderer_mailbox,
                .size = &self.io.size,
                .terminal = &self.io.terminal,
                .osc_color_report_format = .none,
                .clipboard_write = .deny,
                .clipboard_write_limit = 0,
                .enquiry_response = "",
                .xt_checksum_report = false,
            }),
        };
    }

    fn deinit(self: *TestTermio, alloc: Allocator) void {
        self.io.terminal_stream.deinit();
        self.io.terminal.deinit(alloc);
        self.io.mailbox.deinit(alloc);
        self.renderer_mailbox.destroy(alloc);
        self.renderer_wakeup.deinit();
    }
};

/// Expect `target` to show what `source` shows in its active area and the
/// `history` rows above it, and to be in the same state.
fn expectSameScreen(
    source: *const terminalpkg.Terminal,
    target: *const terminalpkg.Terminal,
    history: usize,
) !void {
    const testing = std.testing;
    try testing.expectEqual(source.screens.active_key, target.screens.active_key);

    const a_pages = &source.screens.active.pages;
    const b_pages = &target.screens.active.pages;
    try testing.expectEqual(source.rows + history, b_pages.total_rows);
    const skipped = a_pages.total_rows - b_pages.total_rows;

    for (0..b_pages.total_rows) |y| for (0..source.cols) |x| {
        errdefer std.debug.print("mismatch at x={} y={}\n", .{ x, y });
        const a = a_pages.getCell(.{ .screen = .{
            .x = @intCast(x),
            .y = @intCast(skipped + y),
        } }).?;
        const b = b_pages.getCell(.{ .screen = .{
            .x = @intCast(x),
            .y = @intCast(y),
        } }).?;
        const a_page = a.node.page();
        const b_page = b.node.page();

        try testing.expectEqual(a.row.wrap, b.row.wrap);
        try testing.expectEqual(a.cell.wide, b.cell.wide);
        try testing.expectEqual(a.cell.content_tag, b.cell.content_tag);
        switch (a.cell.content_tag) {
            .codepoint, .codepoint_grapheme => {
                try testing.expectEqual(a.cell.codepoint(), b.cell.codepoint());
                try testing.expect(a.style().eql(b.style()));
            },
            .bg_color_palette => try testing.expectEqual(
                a.cell.content.color_palette,
                b.cell.content.color_palette,
            ),
            .bg_color_rgb => try testing.expectEqual(
                a.cell.content.color_rgb,
                b.cell.content.color_rgb,
            ),
        }
        if (a.cell.content_tag == .codepoint_grapheme) try testing.expectEqualSlices(
            u21,
            a_page.lookupGrapheme(a.cell).?,
            b_page.lookupGrapheme(b.cell).?,
        );

        try testing.expectEqual(a.cell.hyperlink, b.cell.hyperlink);
        if (a.cell.hyperlink) {
            const a_link = a_page.hyperlink_set.get(a_page.memory, a_page.lookupHyperlink(a.cell).?);
            const b_link = b_page.hyperlink_set.get(b_page.memory, b_page.lookupHyperlink(b.cell).?);
            try testing.expectEqualStrings(
                a_link.uri.slice(a_page.memory),
                b_link.uri.slice(b_page.memory),
            );
        }
    };

    const a_cursor = &source.screens.active.cursor;
    const b_cursor = &target.screens.active.cursor;
    try testing.expectEqual(a_cursor.x, b_cursor.x);
    try testing.expectEqual(a_cursor.y, b_cursor.y);
    try testing.expectEqual(a_cursor.pending_wrap, b_cursor.pending_wrap);
    try testing.expect(a_cursor.style.eql(b_cursor.style));

    try testing.expectEqual(source.modes.values, target.modes.values);
    try testing.expectEqual(source.scrolling_region, target.scrolling_region);
    try testing.expectEqual(source.colors.palette.current, target.colors.palette.current);
    try testing.expectEqual(source.colors.foreground.get(), target.colors.foreground.get());
    try testing.expectEqual(source.colors.background.get(), target.colors.background.get());
}

/// Feed `input` to a terminal set up as Termio does, and expect its snapshot
/// to rebuild it with `history` rows above the active area.
fn testSnapshotRoundTrip(
    input: []const u8,
    scrollback_rows: usize,
    history: usize,
) !void {
    const testing = std.testing;
    const alloc = testing.allocator;

    var source: terminalpkg.Terminal = try .init(testing.io, alloc, .{
        .cols = 20,
        .rows = 5,
        .max_scrollback_bytes = null,
        .default_modes = .{ .grapheme_cluster = true, .cursor_blinking = true },
        .colors = .{
            .background = .init(.{ .r = 1, .g = 2, .b = 3 }),
            .foreground = .init(.{ .r = 4, .g = 5, .b = 6 }),
            .cursor = .unset,
            .palette = .default,
        },
    });
    defer source.deinit(alloc);
    var source_stream = source.vtStream();
    defer source_stream.deinit();
    source_stream.nextSlice(input);

    var builder: std.Io.Writer.Allocating = .init(alloc);
    defer builder.deinit();
    try formatVtSnapshot(&source, scrollback_rows, &builder.writer);

    var target: terminalpkg.Terminal = try .init(testing.io, alloc, .{
        .cols = 20,
        .rows = 5,
        .max_scrollback_bytes = null,
    });
    defer target.deinit(alloc);
    var target_stream = target.vtStream();
    defer target_stream.deinit();
    target_stream.nextSlice(builder.writer.buffered());

    try expectSameScreen(&source, &target, history);
}

/// Parse a snapshot and then `rest` in a new terminal, and expect the screen
/// that the source has.
fn expectSnapshotJoins(
    source: *const terminalpkg.Terminal,
    snapshot: VtSnapshot,
    rest: []const u8,
) !void {
    const testing = std.testing;
    const alloc = testing.allocator;
    var target: terminalpkg.Terminal = try .init(testing.io, alloc, .{
        .cols = snapshot.cols,
        .rows = snapshot.rows,
    });
    defer target.deinit(alloc);
    var stream = target.vtStream();
    defer stream.deinit();
    stream.nextSlice(snapshot.vt);
    stream.nextSlice(rest);
    try expectSameScreen(source, &target, 0);
}

test "vt snapshot: tee offsets and the parsed offset" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var t: TestTermio = undefined;
    try t.init(alloc);
    defer t.deinit(alloc);

    // Output from before the tee is installed counts too.
    t.io.processOutput("hello ");

    const Tee = struct {
        io: *Termio,
        offsets: [2]u64 = undefined,
        count: usize = 0,
        pending: ?VtSnapshot = null,

        /// The tee runs before the chunk is parsed, so a snapshot taken here
        /// is one with a chunk that was teed but not parsed.
        fn cb(ud: ?*anyopaque, _: [*]const u8, _: usize, offset: u64) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.offsets[self.count] = offset;
            self.count += 1;
            if (self.count == 2) self.pending = self.io.snapshotVt(testing.allocator, 0) catch null;
        }
    };
    var tee: Tee = .{ .io = &t.io };
    t.io.pty_tee_cb = &Tee.cb;
    t.io.pty_tee_userdata = &tee;

    t.io.processOutput("world");
    t.io.processOutput("\r\nagain");
    try testing.expectEqual([2]u64{ 6, 11 }, tee.offsets);

    const pending = tee.pending orelse return error.TestUnexpectedResult;
    defer alloc.free(pending.vt);
    try testing.expectEqual(11, pending.offset);
    try testing.expectEqual(20, pending.cols);
    try testing.expectEqual(5, pending.rows);
    try expectSnapshotJoins(&t.io.terminal, pending, "\r\nagain");

    const settled = try t.io.snapshotVt(alloc, 0);
    defer alloc.free(settled.vt);
    try testing.expectEqual(18, settled.offset);
    try expectSnapshotJoins(&t.io.terminal, settled, "");
}

test "vt snapshot: output that ends inside a sequence" {
    const testing = std.testing;
    const alloc = testing.allocator;

    // Each case is the output before the snapshot and the output after it.
    for ([_][2][]const u8{
        .{ "a\x1b[3", "1mred" },
        .{ "a\x1b", "[1mbold" },
        .{ "a\xe6\xbc", "\xa2b" },
        .{ "a\x1b]8;;https://exam", "ple.com\x1b\\b\x1b]8;;\x1b\\" },
    }) |case| {
        var t: TestTermio = undefined;
        try t.init(alloc);
        defer t.deinit(alloc);

        t.io.processOutput(case[0]);
        const snapshot = try t.io.snapshotVt(alloc, 0);
        defer alloc.free(snapshot.vt);
        try testing.expectEqual(case[0].len, snapshot.offset);

        t.io.processOutput(case[1]);
        try expectSnapshotJoins(&t.io.terminal, snapshot, case[1]);
    }
}

test "vt snapshot: refused when no offset describes the screen" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var t: TestTermio = undefined;
    try t.init(alloc);
    defer t.deinit(alloc);

    t.io.output_parsing = 1;
    try testing.expectError(error.ChunkInProgress, t.io.snapshotVt(alloc, 0));
    t.io.output_parsing = 0;

    // An APC no one handles, longer than what is kept of a sequence.
    const payload: [continuation_max_bytes]u8 = @splat('x');
    t.io.processOutput("a\x1b_");
    t.io.processOutput(&payload);
    try testing.expectError(error.SequenceTooLong, t.io.snapshotVt(alloc, 0));

    t.io.processOutput("\x1b\\b");
    const snapshot = try t.io.snapshotVt(alloc, 0);
    defer alloc.free(snapshot.vt);
    try testing.expectEqual(3 + payload.len + 3, snapshot.offset);
    try expectSnapshotJoins(&t.io.terminal, snapshot, "");
}

test "vt snapshot: refused while an earlier chunk is not parsed" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var t: TestTermio = undefined;
    try t.init(alloc);
    defer t.deinit(alloc);

    // Two threads can be in processOutput at once, and the one with the later
    // offset can parse first. Here the second chunk arrives while the first
    // one is still in the tee, which gives the same order on one thread.
    const Tee = struct {
        io: *Termio,
        offsets: [2]u64 = undefined,
        count: usize = 0,
        between: SnapshotVtError!VtSnapshot = error.OutOfMemory,

        fn cb(ud: ?*anyopaque, _: [*]const u8, _: usize, offset: u64) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.offsets[self.count] = offset;
            self.count += 1;
            if (self.count > 1) return;
            self.io.processOutput("second");
            self.between = self.io.snapshotVt(testing.allocator, 0);
        }
    };
    var tee: Tee = .{ .io = &t.io };
    t.io.pty_tee_cb = &Tee.cb;
    t.io.pty_tee_userdata = &tee;

    t.io.processOutput("one ");
    try testing.expectEqual([2]u64{ 0, 4 }, tee.offsets);
    if (tee.between) |snapshot| {
        alloc.free(snapshot.vt);
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.ChunkInProgress, err);

    const settled = try t.io.snapshotVt(alloc, 0);
    defer alloc.free(settled.vt);
    try testing.expectEqual(10, settled.offset);
    try expectSnapshotJoins(&t.io.terminal, settled, "");
}

test "vt snapshot: colors and attributes" {
    try testSnapshotRoundTrip(
        // A changed palette, foreground and background.
        "\x1b]4;1;rgb:10/20/30\x1b\\\x1b]10;rgb:aa/bb/cc\x1b\\\x1b]11;rgb:11/22/33\x1b\\" ++
            "\x1b[1;31mred\x1b[0m \x1b[2;3;4;9mmix\x1b[0m\r\n" ++
            "\x1b[4:3;58;2;1;2;3;38;2;10;20;30;48;5;200mfancy\x1b[0m plain\r\n" ++
            // Erased with a background, which leaves cells without text.
            "ab\x1b[44m\x1b[K\x1b[0m\r\n" ++
            "\x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\ after\r\n" ++
            // The pen that later output uses.
            "\x1b[7;32m",
        0,
        0,
    );
}

test "vt snapshot: cursor" {
    try testSnapshotRoundTrip("one\r\ntwo\r\nthree\x1b[2;7H", 0, 0);

    // With a wrap pending at the right edge.
    try testSnapshotRoundTrip("01234567890123456789", 0, 0);

    // In a scrolling region, in origin mode.
    try testSnapshotRoundTrip("one\r\ntwo\r\nthree\x1b[2;4r\x1b[?6h\x1b[2;3H", 0, 0);
}

test "vt snapshot: wide characters" {
    try testSnapshotRoundTrip("ab\u{6F22}\u{5B57}c\r\n\u{1F600}!", 0, 0);

    // One that does not fit at the end of the row and wraps.
    try testSnapshotRoundTrip("0123456789012345678\u{6F22}x", 0, 0);

    // One cluster of several codepoints. The source clusters by default, and
    // a stock terminal does not.
    try testSnapshotRoundTrip("\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}!", 0, 0);
}

test "vt snapshot: wrapped lines" {
    const long = "the quick brown fox jumps over the lazy dog";
    try testSnapshotRoundTrip(long ++ "\r\nnext", 0, 0);

    // The modes that would get in the way of writing the lines again.
    try testSnapshotRoundTrip(long ++ "\r\nnext\x1b[?7l", 0, 0);
    try testSnapshotRoundTrip(long ++ "\r\nnext\x1b[4h", 0, 0);
}

test "vt snapshot: alternate screen" {
    try testSnapshotRoundTrip(
        "primary\r\n\x1b[?1049h\x1b[2J\x1b[3;3Halt\x1b[?25l",
        100,
        0,
    );
}

test "vt snapshot: scrollback limit" {
    // 30 lines on 5 rows leave 25 rows of history.
    const lines = comptime lines: {
        var text: []const u8 = "0";
        for (1..30) |i| text = text ++ std.fmt.comptimePrint("\r\n{d}", .{i});
        break :lines text;
    };
    try testSnapshotRoundTrip(lines, 0, 0);
    try testSnapshotRoundTrip(lines, 10, 10);
    try testSnapshotRoundTrip(lines, 1000, 25);

    // Blank rows at the bottom keep the history where it is.
    try testSnapshotRoundTrip(lines ++ "\x1b[2;1H\x1b[J", 10, 10);
}
