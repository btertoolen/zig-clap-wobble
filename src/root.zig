const std = @import("std");
const testing = std.testing;

const clap = @import("clap-bindings");

fn logToFile(message: []const u8) void {
    const file = std.fs.cwd().openFile("/tmp/wobble_debug.log", .{ .mode = .read_write }) catch {
        return;
    };
    defer file.close();
    const pos = file.getEndPos() catch {
        return;
    };
    file.seekTo(pos) catch {
        return;
    };
    file.writer().print("{s}\n", .{message}) catch {
        return;
    };
}

pub const desc = clap.Plugin.Descriptor{
    .clap_version = clap.version,
    .id = "eu.btertoolen.wobble-demo",
    .name = "wobble demo",
    .vendor = "btertoolen",
    .url = "btertoolen.eu",
    .manual_url = "",
    .support_url = "",
    .version = "1.0.0",
    .description = "a simple wobble effect.",
    .features = &[_:null]?[*:0]const u8{
        clap.Plugin.features.audio_effect,
        clap.Plugin.features.note_effect,
        null,
    },
};

pub const Param = enum {
    gain,
    lfo_frequency,
    lfo2_frequency,
    lfo2_amplitude,
};

const ParamValues = std.EnumArray(Param, f64);

const param_count = std.meta.fields(Param).len;

const param_defaults: std.enums.EnumFieldStruct(Param, f64, null) = .{
    .gain = 1,
    .lfo_frequency = 1,
    .lfo2_frequency = 1,
    .lfo2_amplitude = 5,
};

allocator: std.mem.Allocator,
plugin: clap.Plugin,
host: *const clap.Host,
param_values: ParamValues = ParamValues.init(param_defaults),
sample_rate: ?f64 = null,
lfo_phase: f64 = 0.0,
lfo2_phase: f64 = 0.0,

fn fromPlugin(plugin: *const clap.Plugin) *@This() {
    return @ptrCast(@alignCast(plugin.plugin_data));
}

pub fn create(host: *const clap.Host, allocator: std.mem.Allocator) !*const clap.Plugin {
    const clap_demo = try allocator.create(@This());
    errdefer allocator.destroy(clap_demo);
    clap_demo.* = .{
        .allocator = allocator,
        .plugin = .{
            .descriptor = &desc,
            .plugin_data = clap_demo,
            .init = init,
            .destroy = destroy,
            .activate = activate,
            .deactivate = deactivate,
            .startProcessing = startProcessing,
            .stopProcessing = stopProcessing,
            .reset = reset,
            .process = process,
            .getExtension = getExtension,
            .onMainThread = onMainThread,
        },
        .host = host,
        .lfo_phase = 0.0,
    };
    return &clap_demo.plugin;
}

fn init(plugin: *const clap.Plugin) callconv(.C) bool {
    _ = plugin;
    return true;
}

fn destroy(plugin: *const clap.Plugin) callconv(.C) void {
    var clap_demo = fromPlugin(plugin);
    clap_demo.allocator.destroy(clap_demo);
}

fn activate(
    plugin: *const clap.Plugin,
    sample_rate: f64,
    _: u32,
    _: u32,
) callconv(.C) bool {
    var clap_demo = fromPlugin(plugin);
    clap_demo.sample_rate = sample_rate;
    logToFile("init\n");
    return true;
}

fn deactivate(_: *const clap.Plugin) callconv(.C) void {}

fn startProcessing(_: *const clap.Plugin) callconv(.C) bool {
    return true;
}

fn stopProcessing(_: *const clap.Plugin) callconv(.C) void {}

fn reset(_: *const clap.Plugin) callconv(.C) void {}

fn process(plugin: *const clap.Plugin, clap_process: *const clap.Process) callconv(.C) clap.Process.Status {
    var clap_demo = fromPlugin(plugin);

    if (clap_process.audio_outputs_count <= 0 or clap_process.audio_inputs_count <= 0) {
        return .@"continue";
    }

    const out = clap_process.audio_outputs[0].data32.?;
    const in = clap_process.audio_inputs[0].data32.?;
    const channel_count = clap_process.audio_outputs[0].channel_count;

    const lfo2_frequency = clap_demo.param_values.get(.lfo2_frequency);
    const frequency_modifier = @sin(clap_demo.lfo2_phase * 2.0 * std.math.pi) * clap_demo.param_values.get(.lfo2_amplitude);

    const events = clap_process.in_events;
    const event_count = events.size(events);
    var next_event_index: u32 = 0;
    var next_event: ?*const clap.events.Header =
        if (event_count > 0) events.get(events, 0) else null;

    var sample: u32 = 0;
    while (sample < clap_process.frames_count) : (sample += 1) {
        // event processing
        while (next_event != null and next_event.?.sample_offset == sample) {
            clap_demo.handleInboundEvent(next_event.?);
            next_event_index += 1;
            next_event = if (next_event_index < event_count)
                events.get(events, next_event_index)
            else
                null;
        }

        // audio processing
        clap_demo.lfo2_phase += lfo2_frequency / clap_demo.sample_rate.?;
        if (clap_demo.lfo2_phase >= 1.0) clap_demo.lfo2_phase -= 1.0;

        const frequency = clap_demo.param_values.get(.lfo_frequency) - frequency_modifier;

        const sample_gain: f32 = @floatCast(
            @sin(clap_demo.lfo_phase * 2.0 * std.math.pi) * clap_demo.param_values.get(.gain),
        );

        for (0..channel_count) |channel| {
            out[channel][sample] = in[channel][sample] * sample_gain;
        }

        clap_demo.lfo_phase += frequency / clap_demo.sample_rate.?;
        if (clap_demo.lfo_phase >= 1.0) clap_demo.lfo_phase -= 1.0;
    }

    return .@"continue";
}

fn handleInboundEvent(clap_demo: *@This(), event_header: *const clap.events.Header) void {
    if (event_header.space_id != clap.events.core_space_id) {
        return;
    }

    switch (event_header.type) {
        .param_value => {
            logToFile("Param event\n");
            const value_event = @as(*const clap.events.ParamValue, @ptrCast(@alignCast(event_header)));
            const param_tag: Param = @enumFromInt(@intFromEnum(value_event.param_id));
            clap_demo.param_values.set(param_tag, value_event.value);
        },
        .note_on => {
            logToFile("note_on!\n");
            clap_demo.lfo_phase = 0.0;
            clap_demo.lfo2_phase = 0.0;
        },
        .note_off => {
            logToFile("note_off!\n");
            clap_demo.lfo_phase = 0.0;
            clap_demo.lfo2_phase = 0.0;
        },
        .transport => {
            logToFile("Transport event\n");
            const transport_event = @as(*const clap.events.Transport, @ptrCast(@alignCast(event_header)));
            if (transport_event.flags.is_playing) {
                logToFile("Transport started! Resetting phases.\n");
                clap_demo.lfo_phase = 0.0;
                clap_demo.lfo2_phase = 0.0;
            }
        },
        else => {},
    }
}

fn eql(a: [*:0]const u8, b: [*:0]const u8) bool {
    return std.mem.orderZ(u8, a, b) == .eq;
}

fn getExtension(_: *const clap.Plugin, id: [*:0]const u8) callconv(.C) ?*const anyopaque {
    if (eql(clap.ext.note_ports.id, id)) {
        return &note_ports.extension;
    } else if (eql(clap.ext.audio_ports.id, id)) {
        return &audio_ports.extension;
    } else if (eql(clap.ext.voice_info.id, id)) {
        return &voice_info.extension;
    } else if (eql(clap.ext.state.id, id)) {
        return &state.extension;
    } else if (eql(clap.ext.params.id, id)) {
        return &params.extension;
    } else {
        return null;
    }
}

fn onMainThread(_: *const clap.Plugin) callconv(.C) void {}

const note_ports = struct {
    const extension = clap.ext.note_ports.Plugin{
        .count = count,
        .get = get,
    };

    fn count(_: *const clap.Plugin, is_input: bool) callconv(.C) u32 {
        return switch (is_input) {
            true => 1,
            false => 0,
        };
    }

    fn get(
        _: *const clap.Plugin,
        index: u32,
        is_input: bool,
        info: *clap.ext.note_ports.Info,
    ) callconv(.C) bool {
        if (is_input and index == 0) {
            info.* = .{
                .id = @enumFromInt(0),
                .supported_dialects = .{ .clap = true, .midi = true, .midi_mpe = true, .midi2 = true },
                .preferred_dialect = .clap,
                .name = undefined,
            };
            _ = std.fmt.bufPrintZ(&info.name, "{s}", .{"Note Port"}) catch unreachable;
            return true;
        } else {
            logToFile("denied");
            return false;
        }
    }
};

const audio_ports = struct {
    const extension = clap.ext.audio_ports.Plugin{
        .count = count,
        .get = get,
    };

    fn count(_: *const clap.Plugin, is_input: bool) callconv(.C) u32 {
        return switch (is_input) {
            true => 1, // 1 input port
            false => 1, // 1 output port
        };
    }

    fn get(
        _: *const clap.Plugin,
        index: u32,
        is_input: bool,
        info: *clap.ext.audio_ports.Info,
    ) callconv(.C) bool {
        if (is_input and index == 0) {
            info.* = .{
                .id = @enumFromInt(1),
                .name = undefined,
                .flags = .{ .is_main = true },
                .channel_count = 2,
                .port_type = clap.ext.audio_ports.port_stereo,
                .in_place_pair = @enumFromInt(0),
            };
            _ = std.fmt.bufPrintZ(&info.name, "{s}", .{"Audio Input"}) catch unreachable;
            return true;
        } else if (!is_input and index == 0) {
            info.* = .{
                .id = @enumFromInt(0),
                .name = undefined,
                .flags = .{ .is_main = true },
                .channel_count = 2,
                .port_type = clap.ext.audio_ports.port_stereo,
                .in_place_pair = @enumFromInt(1),
            };
            _ = std.fmt.bufPrintZ(&info.name, "{s}", .{"Audio Output"}) catch unreachable;
            return true;
        } else {
            return false;
        }
    }
};

const state = struct {
    const extension = clap.ext.state.Plugin{
        .save = save,
        .load = load,
    };

    const chunk_size = 256;
    const max_size = chunk_size * param_count;

    fn save(plugin: *const clap.Plugin, stream: *const clap.OStream) callconv(.C) bool {
        // in a real plugin you should write an actual serializer
        // TODO add this to save state

        const clap_demo = fromPlugin(plugin);
        var param_values = clap_demo.param_values.iterator();
        // loop through each param, write it to out stream in the form `param_id=value;`
        while (param_values.next()) |param| {
            var buffer = [_]u8{0} ** chunk_size;
            const param_serialized = std.fmt.bufPrint(
                &buffer,
                "{}={d};",
                .{ @intFromEnum(param.key), param.value.* },
            ) catch unreachable;
            var written: u31 = 0;
            while (written < param_serialized.len) {
                const remaining = param_serialized[written..];
                const amt: u64 = switch (stream.write(stream, remaining.ptr, remaining.len)) {
                    .write_error, @as(clap.OStream.Result, @enumFromInt(0)) => return false,
                    _ => |bytes| @intCast(@intFromEnum(bytes)),
                };
                written += @intCast(amt);
            }
        }
        return true;
    }

    fn load(plugin: *const clap.Plugin, stream: *const clap.IStream) callconv(.C) bool {
        // in a real plugin you should write an actual deserializer
        // TODO add this to save state
        var buffer = [_]u8{0} ** max_size;
        // read the stream into `buffer` until the stream is empty.
        var total_read: usize = 0;
        while (readStream(buffer[total_read..], stream)) |read| {
            total_read += read;
        } else |err| {
            switch (err) {
                error.ReadError => return false,
                error.EndOfFile => {},
            }
        }

        // don't try to parse an empty buffer
        if (total_read == 0) {
            return false;
        }

        var clap_demo = fromPlugin(plugin);
        // the part of the buffer that was read into is 0..total_read, but we wanna skip the last
        // semicolon so we don't have to deal with it in the split logic
        const read_buffer = buffer[0 .. total_read - 1];
        var param_values = std.mem.splitSequence(u8, read_buffer, ";");
        while (param_values.next()) |param_serialized| {
            const seperator_index = std.mem.indexOfScalarPos(u8, param_serialized, 0, '=') orelse return false;
            const param_bytes = param_serialized[0..seperator_index];
            const param_id = std.fmt.parseInt(u8, param_bytes, 10) catch return false;
            const param_tag: Param = @enumFromInt(param_id);
            const value_bytes = param_serialized[seperator_index + 1 ..];
            const param_value = std.fmt.parseFloat(f64, value_bytes) catch return false;
            clap_demo.param_values.set(param_tag, param_value);
        }
        return true;
    }

    fn readStream(buffer: []u8, stream: *const clap.IStream) !usize {
        return switch (stream.read(stream, buffer.ptr, buffer.len)) {
            .read_error => error.ReadError,
            .end_of_file => error.EndOfFile,
            _ => |bytes| @intCast(@intFromEnum(bytes)),
        };
    }
};

const params = struct {
    const extension = clap.ext.params.Plugin{
        .count = count,
        .getInfo = getInfo,
        .getValue = getValue,
        .valueToText = valueToText,
        .textToValue = textToValue,
        .flush = flush,
    };

    fn count(_: *const clap.Plugin) callconv(.C) u32 {
        return param_count;
    }

    const basic_flags = clap.ext.params.Info.Flags{
        .is_automatable = true,
    };
    const stepped_flags = clap.ext.params.Info.Flags{
        .is_stepped = true,
        .is_automatable = true,
    };
    const mod_flags = clap.ext.params.Info.Flags{
        .is_automatable = true,
        .is_modulatable = true,
        .is_modulatable_per_note_id = true,
        .is_modulatable_per_key = true,
    };

    fn getInfo(
        _: *const clap.Plugin,
        index: u32,
        info: *clap.ext.params.Info,
    ) callconv(.C) bool {
        switch (index) {
            0 => {
                info.* = .{
                    .id = @enumFromInt(@intFromEnum(Param.gain)),
                    .flags = mod_flags,
                    .cookie = null,
                    .name = undefined,
                    .module = undefined,
                    .min_value = 0,
                    .max_value = 5,
                    .default_value = param_defaults.gain,
                };
                _ = std.fmt.bufPrintZ(&info.name, "{s}", .{"Gain"}) catch unreachable;
                _ = std.fmt.bufPrintZ(&info.module, "{s}", .{""}) catch unreachable;
                return true;
            },
            1 => {
                info.* = .{
                    .id = @enumFromInt(@intFromEnum(Param.lfo_frequency)),
                    .flags = mod_flags,
                    .cookie = null,
                    .name = undefined,
                    .module = undefined,
                    .min_value = 0,
                    .max_value = 50,
                    .default_value = param_defaults.lfo_frequency,
                };
                _ = std.fmt.bufPrintZ(&info.name, "{s}", .{"Frequency"}) catch unreachable;
                _ = std.fmt.bufPrintZ(&info.module, "{s}", .{""}) catch unreachable;
                return true;
            },
            2 => {
                info.* = .{
                    .id = @enumFromInt(@intFromEnum(Param.lfo2_frequency)),
                    .flags = mod_flags,
                    .cookie = null,
                    .name = undefined,
                    .module = undefined,
                    .min_value = 0,
                    .max_value = 50,
                    .default_value = param_defaults.lfo2_frequency,
                };
                _ = std.fmt.bufPrintZ(&info.name, "{s}", .{"LFO 2 Frequency"}) catch unreachable;
                _ = std.fmt.bufPrintZ(&info.module, "{s}", .{""}) catch unreachable;
                return true;
            },
            3 => {
                info.* = .{
                    .id = @enumFromInt(@intFromEnum(Param.lfo2_amplitude)),
                    .flags = mod_flags,
                    .cookie = null,
                    .name = undefined,
                    .module = undefined,
                    .min_value = 0,
                    .max_value = 50,
                    .default_value = param_defaults.lfo2_amplitude,
                };
                _ = std.fmt.bufPrintZ(&info.name, "{s}", .{"LFO 2 Amplitude"}) catch unreachable;
                _ = std.fmt.bufPrintZ(&info.module, "{s}", .{""}) catch unreachable;
                return true;
            },

            else => return false,
        }
    }

    fn getValue(plugin: *const clap.Plugin, id: clap.Id, value: *f64) callconv(.C) bool {
        const clap_demo = fromPlugin(plugin);
        value.* = clap_demo.param_values.get(@enumFromInt(@intFromEnum(id)));
        return true;
    }

    fn valueToText(
        _: *const clap.Plugin,
        id: clap.Id,
        value: f64,
        out_buffer: [*]u8,
        out_buffer_capacity: u32,
    ) callconv(.C) bool {
        const buffer_slice = out_buffer[0..out_buffer_capacity];
        const param_id: Param = @enumFromInt(@intFromEnum(id));
        switch (param_id) {
            .gain => {
                _ = std.fmt.bufPrintZ(buffer_slice, "{d:.3}", .{value}) catch unreachable;
                return true;
            },
            .lfo_frequency => {
                _ = std.fmt.bufPrintZ(buffer_slice, "{d:.3}", .{value}) catch unreachable;
                return true;
            },
            .lfo2_frequency => {
                _ = std.fmt.bufPrintZ(buffer_slice, "{d:.3}", .{value}) catch unreachable;
                return true;
            },
            .lfo2_amplitude => {
                _ = std.fmt.bufPrintZ(buffer_slice, "{d:.3}", .{value}) catch unreachable;
                return true;
            },
        }
    }

    fn textToValue(
        _: *const clap.Plugin,
        id: clap.Id,
        value_text: [*:0]const u8,
        out_value: *f64,
    ) callconv(.C) bool {
        const value_slice = value_text[0..std.mem.len(value_text)];
        const param_tag: Param = @enumFromInt(@intFromEnum(id));
        switch (param_tag) {
            .gain => {
                const value = parseNumParam(value_slice) catch return false;
                out_value.* = std.math.clamp(value, 0, 5);
                return true;
            },
            .lfo_frequency => {
                const value = parseNumParam(value_slice) catch return false;
                out_value.* = std.math.clamp(value, 0, 50);
                return true;
            },
            .lfo2_frequency => {
                const value = parseNumParam(value_slice) catch return false;
                out_value.* = std.math.clamp(value, 0, 50);
                return true;
            },
            .lfo2_amplitude => {
                const value = parseNumParam(value_slice) catch return false;
                out_value.* = std.math.clamp(value, 0, 50);
                return true;
            },
        }
    }

    fn parseNumParam(value_text: []const u8) !f64 {
        const number_end = std.mem.indexOfNone(u8, value_text, "1234567890.-") orelse value_text.len;
        const number_slice = value_text[0..number_end];
        return std.fmt.parseFloat(f64, number_slice);
    }

    fn flush(
        plugin: *const clap.Plugin,
        in: *const clap.events.InputEvents,
        _: *const clap.events.OutputEvents,
    ) callconv(.C) void {
        var clap_demo = fromPlugin(plugin);

        const event_count = in.size(in);
        var event_index: u32 = 0;
        while (event_index < event_count) : (event_index += 1) {
            const next_event = in.get(in, event_index);
            clap_demo.handleInboundEvent(next_event);
        }
    }
};

const voice_info = struct {
    const extension = clap.ext.voice_info.Plugin{
        .get = get,
    };
    fn get(_: *const clap.Plugin, info: *clap.ext.voice_info.Info) callconv(.C) bool {
        info.* = .{
            .voice_count = 1,
            .voice_capacity = 1,
            .flags = .{ .supports_overlapping_notes = true },
        };
        return true;
    }
};
