//! Maps desktop interaction to headless model-service commands between frames.
const avatar_import = @import("../../platform/windows/images/provider_import.zig");
const std = @import("std");
const base = @import("zigui_base");
const ui = @import("zigui_ui");
const shell = @import("autocode_shell");
const component = @import("zigui_model_services_view");
const api = @import("autocode_model_services_contract");
const backend = @import("autocode_model_services");

const Page = shell.SettingsPage;
const ModelPage = component.Page;
const Allocator = std.mem.Allocator;
const Clipboard = ui.Clipboard;

const links = @import("../../platform/windows/system/links.zig");

const protocols = std.enums.values(api.Protocol);
const protocol_labels = labels: {
    var labels: [protocols.len][]const u8 = undefined;
    for (protocols, &labels) |protocol, *label| label.* = switch (protocol) {
        .openai_chat => "OpenAI Chat",
        .openai_responses => "OpenAI Responses",
        .anthropic_messages => "Anthropic Messages",
    };
    break :labels labels;
};
const preset_choices = choices: {
    const Preset = @FieldType(component.page.Options, "presets");
    var result: [backend.presets.len]@typeInfo(Preset).pointer.child = undefined;
    for (backend.presets, &result) |preset, *choice| choice.* = .{
        .name = preset.name,
        .url = preset.base_url,
        .protocol = @backingInt(@field(api.Protocol, @tagName(preset.protocol))),
    };
    break :choices result;
};

fn previewRoute(a: Allocator, url: []const u8, index: usize) ?[]const u8 {
    if (index >= protocols.len) return null;
    return backend.previewRoute(a, url, protocols[index]);
}

pub const Host = struct {
    service: *backend.Service,
    projection: ?std.heap.ArenaAllocator = null,
    retired: ?std.heap.ArenaAllocator = null,
    revision: ?u64 = null,

    pub fn deinit(self: *Host) void {
        if (self.projection) |*arena| arena.deinit();
        if (self.retired) |*arena| arena.deinit();
    }

    pub fn publish(self: *Host, page: *Page) void {
        const view = if (page.services) |*view| view else return;
        view.options = .{
            .protocols = &protocol_labels,
            .presets = &preset_choices,
            .can_import_avatar = true,
            .preview_url = previewRoute,
            .candidate_purpose = candidatePurpose,
            .candidate_group = backend.modelGroup,
            .max_lines = backend.max_lines,
            .max_keys = backend.max_keys,
            .key_strategy = .round_robin,
        };
        const revision = self.service.revision() orelse {
            view.status = .storage_failed;
            return;
        };
        if (self.revision == revision) return;
        self.project(page) catch {
            // Do not leave a stale projection tied to a snapshot about to be retired.
            view.providers = &.{};
            page.partners.providers = &.{};
            view.status = .storage_failed;
            self.revision = null;
            return;
        };
        self.revision = revision;
    }

    fn project(self: *Host, page: *Page) !void {
        var arena = std.heap.ArenaAllocator.init(self.service.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const rows = try self.service.catalog(a);
        const providers = try a.alloc(component.catalog.Provider, rows.len);
        const partners = try a.alloc(shell.CodingPartnerProvider, rows.len);
        for (rows, providers, partners) |row, *dest, *partner| {
            const keys = try a.alloc(component.catalog.Key, row.keys.len);
            for (row.keys, keys) |key, *target| target.* = .{ .id = key.id, .label = key.label, .enabled = key.enabled };
            const models = try a.alloc(component.catalog.Model, row.models.len);
            for (row.models, models) |model, *target| target.* = .{
                .id = model.id,
                .settings = mapSettings(component.Settings, model.settings),
                .synced = model.synced,
            };
            const line_protocols = try a.alloc(usize, row.line_protocols.len);
            for (row.line_protocols, line_protocols) |protocol, *index| index.* = @backingInt(protocol);
            dest.* = .{
                .id = row.id,
                .name = row.name,
                .avatar = row.avatar,
                .enabled = row.enabled,
                .preferred = row.preferred,
                .can_delete = row.can_delete,
                .has_key_site = row.has_key_site,
                .lines = row.lines,
                .line_names = row.line_names,
                .line_protocols = line_protocols,
                .models = models,
                .keys = keys,
            };
            partner.* = .{ .id = row.id, .name = row.name, .enabled = row.enabled, .available = row.available };
        }
        if (self.retired == null) {
            self.retired = self.projection;
        } else if (self.projection) |*previous| previous.deinit();
        self.projection = arena;
        page.services.?.providers = providers;
        page.partners.providers = partners;
    }

    pub fn beforeFrame(self: *Host, page: *Page) void {
        if (self.retired) |*arena| arena.deinit();
        self.retired = null;
        self.service.retire();
        const result = self.service.poll() orelse return;
        const view = if (page.services) |*view| view else return;
        view.busy = false;
        if (!page.open or page.section != .services or result.revision != self.revision or
            view.selected != result.target.id or view.line_index != result.target.index)
        {
            self.service.clearDiscovery();
            return;
        }
        switch (result.result) {
            .detected => |checks| {
                view.key_check_len = @min(checks.len, view.key_checks.len);
                for (checks[0..view.key_check_len], view.key_checks[0..view.key_check_len]) |check, *dest| {
                    dest.* = .{ .id = check.id, .result = switch (check.result) {
                        .success => |count| .{ .success = count },
                        .unauthorized => .unauthorized,
                        .tls_failed => .tls_failed,
                        .timeout => .timeout,
                        .failed => .failed,
                    } };
                }
                view.status = .detected;
            },
            .candidates => |models| view.showDiscovery(models),
            .tls_failed => view.status = .tls_failed,
            .request_failed => view.status = .request_failed,
        }
    }

    pub fn stop(self: *Host) void {
        self.service.stop();
    }

    pub fn afterWindowFrame(self: *Host, page: *Page, window: *ui.platform.Window, locale: @import("autocode_i18n").Locale) void {
        if (page.open and page.section == .services) if (page.services) |*view| if (view.action) |action| {
            if (action == .pick_provider_avatar) {
                view.clearAction();
                view.finishAvatarPick(action.pick_provider_avatar, self.pickAvatar(window, locale));
                if (!window.closed) window.waker().wake();
                return;
            }
        };
        self.afterFrame(page, window.waker(), window.ctx.clipboard);
    }

    fn pickAvatar(self: *Host, window: *ui.platform.Window, locale: @import("autocode_i18n").Locale) !?[]u8 {
        const a = self.service.gpa;
        const title = if (locale == .zh_cn) "选择服务商头像（PNG、JPEG、GIF、ICO）" else "Choose provider avatar (PNG, JPEG, GIF, ICO)";
        const path = try window.pickPath(a, title, .file) orelse return null;
        defer a.free(path);
        return try avatar_import.load(a, self.service.io, path);
    }
    pub fn afterFrame(self: *Host, page: *Page, waker: base.Waker, clipboard: ?Clipboard) void {
        const view = if (page.services) |*view| view else return;
        if (!page.open or page.section != .services) {
            self.stop();
            view.busy = false;
            view.hide();
            return;
        }
        if (!view.discovery.is_open) self.service.clearDiscovery();
        const action = view.action orelse return;
        if (action == .pick_provider_avatar) {
            view.clearAction();
            return;
        }
        const status = self.apply(view, action, waker, clipboard) catch |err| failureStatus(action, err);
        view.status = status;
        self.publish(page);
        if (view.discovery.is_open and self.service.discoveryTarget() == null) view.discovery.close();
        const saved = view.status == .saved;
        view.clearAction();
        if (action == .edit_line) page.finishServiceCommit(saved);
        waker.wake();
    }

    fn apply(self: *Host, view: *ModelPage, action: ModelPage.Action, waker: base.Waker, clipboard: ?Clipboard) !component.page.Status {
        switch (action) {
            .copy_key => |item| {
                const clip = clipboard orelse return error.ClipboardUnavailable;
                var key = try self.service.readKey(.{ .id = item.id, .key_id = item.key_id }, false);
                defer key.deinit();
                if (!clip.write(key.bytes)) return error.ClipboardUnavailable;
                return .key_copied;
            },
            .reveal_key => |request| {
                const item = request.target;
                if (view.selected != item.id or view.form_open or view.route_settings.is_open or
                    view.model_settings.is_open or view.discovery.is_open) return error.NotFound;
                var key = try self.service.readKey(.{ .id = item.id, .key_id = item.key_id }, true);
                defer key.deinit();
                try view.revealKey(request, key.bytes);
                return .idle;
            },
            .copy_model_id => |id| {
                const clip = clipboard orelse return error.ClipboardUnavailable;
                if (!clip.write(id)) return error.ClipboardUnavailable;
                return .model_id_copied;
            },
            .key_site => |id| {
                const url = self.service.keySite(id) orelse return error.NotFound;
                try links.open(self.service.gpa, url);
                return view.status;
            },
            else => {},
        }

        var revision = self.revision orelse return error.StorageUnavailable;
        if (action == .copy_endpoint) {
            const clip = clipboard orelse return error.ClipboardUnavailable;
            const item = action.copy_endpoint;
            const saved = try self.service.endpoint(revision, .{ .id = item.id, .index = item.index });
            const address = if (view.inlineEdit(item.id, item.index)) |draft| draft.edit_line.url else saved;
            if (!clip.write(address)) return error.ClipboardUnavailable;
            return .endpoint_copied;
        }
        const target: ?api.Target = switch (action) {
            .detect, .sync => |x| .{ .id = x.id, .index = x.index },
            .test_key => |x| .{ .id = x.id, .index = x.index },
            else => null,
        };
        if (target) |x| if (view.inlineEdit(x.id, x.index)) |draft| {
            const edit = draft.edit_line;
            _ = self.service.execute(revision, .{ .save_line = .{ .id = edit.id, .index = edit.index, .url = edit.url } }, waker) catch |err| {
                view.inline_failed = true;
                return err;
            };
            view.inline_failed = false;
            revision = self.service.revision().?;
        };

        var edits: [backend.max_models]api.ModelEdit = undefined;
        const command = try toCommand(view, action, &edits);
        const outcome = self.service.execute(revision, command, waker) catch |err| {
            // A failed probe startup does not roll back a successfully stored key.
            if (action == .test_key and self.service.revision() != revision) view.secret.clear();
            if (err == error.ProviderKeyMissing) view.key_check_len = 0;
            return err;
        };
        return switch (outcome) {
            .saved => |id| blk: {
                if (id) |created| view.pending_provider = created;
                view.key_check_len = 0;
                break :blk .saved;
            },
            .synced => blk: {
                view.key_check_len = 0;
                break :blk .synced;
            },
            .probing => blk: {
                view.key_check_len = 0;
                view.busy = true;
                break :blk .idle;
            },
            .canceled => blk: {
                view.busy = false;
                break :blk .canceled;
            },
            .unchanged => view.status,
        };
    }
};

fn toCommand(view: *const ModelPage, action: ModelPage.Action, edits: []api.ModelEdit) !api.Command {
    return switch (action) {
        .create => |x| .{ .create = .{
            .name = x.name,
            .url = x.url,
            .key = x.key,
            .avatar = x.avatar,
            .protocol = if (x.protocol < protocols.len) protocols[x.protocol] else return error.InvalidInput,
        } },
        .rename => |x| .{ .rename = .{ .id = x.id, .name = x.name } },
        .delete => |id| .{ .delete = id },
        .enable => |x| .{ .enable = .{ .id = x.id, .enabled = x.enabled } },
        .save_key => |x| .{ .save_key = .{ .id = x.id, .key_id = x.key_id, .label = x.label, .key = x.key } },
        .test_key => |x| .{ .test_key = .{ .id = x.id, .index = x.index, .key = x.key } },
        .remove_key => |x| .{ .remove_key = .{ .id = x.id, .key_id = x.key_id } },
        .enable_key => |x| .{ .enable_key = .{ .id = x.id, .key_id = x.key_id, .enabled = x.enabled } },
        .save_line => |x| .{ .save_line = .{
            .id = x.id,
            .index = x.index,
            .name = x.name,
            .url = x.url,
            .protocol = if (x.protocol < protocols.len) protocols[x.protocol] else return error.InvalidInput,
        } },
        .edit_line => |x| .{ .save_line = .{ .id = x.id, .index = x.index, .url = x.url } },
        .remove_line => |x| .{ .remove_line = .{ .id = x.id, .index = x.index } },
        .detect => |x| .{ .detect = .{ .id = x.id, .index = x.index } },
        .sync => |x| .{ .sync = .{ .id = x.id, .index = x.index } },
        .cancel_probe => .cancel_probe,
        .save_model => |x| .{ .save_model = .{ .id = x.id, .model_id = x.model_id, .settings = mapSettings(api.ModelSettings, x.settings), .create = x.create } },
        .remove_model => |x| .{ .remove_model = .{ .id = x.id, .model = x.model } },
        .remove_model_group => |x| .{ .remove_model_group = .{ .id = x.id, .group = x.group } },
        .pick_models => |x| blk: {
            if (!view.discovery.is_open or view.selected != x.id) return error.NotFound;
            const p = for (view.providers) |row| {
                if (row.id == x.id) break row;
            } else return error.NotFound;
            const candidates = view.discovery.candidates;
            const selection: api.Selection = switch (x.intent) {
                .toggle => |item| if (item.index < candidates.len) .{ .toggle = .{
                    .model = .{ .id = candidates[item.index], .purpose = mapPurpose(api.Purpose, item.purpose) },
                    .add = item.add,
                } } else return error.NotFound,
                .purpose => |item| if (item.index < candidates.len) .{ .purpose = .{
                    .id = candidates[item.index],
                    .purpose = mapPurpose(api.Purpose, item.purpose),
                } } else return error.NotFound,
                .bulk => |add| bulk: {
                    var len: usize = 0;
                    for (0..candidates.len) |i| {
                        if (!view.discovery.shown(p, i)) continue;
                        if (len == edits.len) return error.ProviderModelLimit;
                        const edit = view.discovery.editFor(p, i);
                        edits[len] = .{ .id = edit.id, .purpose = mapPurpose(api.Purpose, edit.purpose) };
                        len += 1;
                    }
                    break :bulk .{ .bulk = .{ .models = edits[0..len], .add = add } };
                },
            };
            break :blk .{ .pick_models = .{ .target = .{ .id = x.id, .index = view.line_index }, .selection = selection } };
        },
        else => unreachable,
    };
}

fn candidatePurpose(id: []const u8) component.Purpose {
    return mapPurpose(component.Purpose, backend.candidatePurpose(id));
}

fn mapPurpose(comptime T: type, purpose: anytype) T {
    return switch (purpose) {
        inline else => |tag| @field(T, @tagName(tag)),
    };
}

fn mapSettings(comptime T: type, source: anytype) T {
    return .{
        .name = source.name,
        .group = source.group,
        .purpose = mapPurpose(@FieldType(T, "purpose"), source.purpose),
        .vision = source.vision,
        .reasoning = source.reasoning,
        .tools = source.tools,
        .efforts = source.efforts,
    };
}

fn failureStatus(action: ModelPage.Action, err: anyerror) component.page.Status {
    return switch (err) {
        error.ClearKeyBeforeChangingLines => .key_origin_changed,
        error.ProviderKeyLimit => .key_limit,
        error.ProviderKeyMissing => .key_missing,
        error.InvalidProviderAvatar => .avatar_failed,
        error.InvalidSealedProviderKey, error.InvalidProviderKey, error.CredentialUnsealFailed, error.CredentialSealFailed, error.CredentialVaultUnavailable => .key_failed,
        error.ClipboardUnavailable => switch (action) {
            .copy_key => .key_failed,
            .copy_model_id => .model_id_copy_failed,
            else => .clipboard_failed,
        },
        error.InvalidProviderUrl, error.ProviderHttpsRequired => .invalid_url,
        error.InvalidInput, error.NotFound, error.ProviderNotFound, error.ProviderModelNotFound, error.ProviderKeyNotFound, error.InvalidProviderKeyLabel, error.InvalidProviderLines, error.ProviderLineNotFound, error.InvalidProviderName, error.InvalidModelId, error.CannotDeletePreset => .invalid_input,
        error.InvalidProviderLineName => .invalid_line_name,
        error.CannotRemoveLastProviderLine => .last_line,
        error.InvalidModelSettings => .invalid_model_settings,
        error.DuplicateProviderLine, error.DuplicateModelId => .duplicate,
        error.ProviderModelLimit => .model_limit,
        error.StaleRevision => .catalog_changed,
        else => .storage_failed,
    };
}
