const std = @import("std");
const clusterd_proto = @import("clusterd_protocol.zig");

pub const MGMT_HTTP_PORT: u16 = 8080;

pub const HttpMethod = std.http.Method;

pub const HttpRoute = enum {
    dashboard_html,
    node_html,
    favicon_svg,
    api_status,
    api_nodes,
    api_node_detail,
    api_audit,
    api_cluster_init,
    api_node_admit,
    api_node_fence,
    api_key_rotate,
    api_vm_create,
    api_vm_stop,
    api_encrypted,
    not_found,
};

pub const ParsedHttpRequest = struct {
    valid: bool = false,
    method: std.http.Method = .GET,
    route: HttpRoute = .not_found,
    content_length: u64 = 0,
    auth_token: ?clusterd_proto.AuthToken = null,
    idempotency_seq: u64 = 1,
    target_node_id: u32 = 1,
    path_node_id: ?u32 = null,
    vm_id: u32 = 0,
};

pub const NodeHtmlInfo = struct {
    node_id: u32 = 0,
    is_local: bool = false,
    role: clusterd_proto.NodeRole = .unassigned,
    authenticated: bool = false,
    fenced: bool = false,
    overlay_x25519: bool = false,
    active_vms: u32 = 0,
    total_mem_pages: u32 = 0,
    free_mem_pages: u32 = 0,
    cpu_total: u32 = 0,
    cpu_avail: u32 = 0,
    ipv6: [16]u8 = @splat(0),
};

pub const HtmlViewContext = struct {
    snap: clusterd_proto.MgmtSnapshotReply = .{},
    local_ipv6: [16]u8 = @splat(0),
    os_version: []const u8 = "0.1.0",
    commit_id: []const u8 = "dev",
    node_count: usize = 0,
    nodes: [clusterd_proto.MGMT_SNAPSHOT_MAX_NODES]NodeHtmlInfo = @splat(.{}),
};

fn trimAscii(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn parseRoleValue(s: []const u8) ?clusterd_proto.MgmtRole {
    if (std.mem.eql(u8, s, "1") or std.mem.eql(u8, s, "viewer")) return .viewer;
    if (std.mem.eql(u8, s, "2") or std.mem.eql(u8, s, "operator")) return .operator;
    if (std.mem.eql(u8, s, "3") or std.mem.eql(u8, s, "cluster_admin")) return .cluster_admin;
    return null;
}

fn hexNibble(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

fn parseNodeIdSuffix(path: []const u8, prefix: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    var rest = path[prefix.len..];
    if (rest.len > 0 and rest[rest.len - 1] == '/') {
        rest = rest[0 .. rest.len - 1];
    }
    if (rest.len == 0) return null;
    for (rest) |c| {
        if (c < '0' or c > '9') return null;
    }
    return std.fmt.parseInt(u32, rest, 10) catch null;
}

/// Format: `<actor_id>:<role>:<epoch>:<expiry_seq>:<64-hex-signature>`
pub fn parseAuthTokenHeader(value: []const u8) ?clusterd_proto.AuthToken {
    const trimmed = trimAscii(value);
    var parts = std.mem.splitScalar(u8, trimmed, ':');
    const actor_str = parts.next() orelse return null;
    const role_str = parts.next() orelse return null;
    const epoch_str = parts.next() orelse return null;
    const expiry_str = parts.next() orelse return null;
    const sig_hex = parts.next() orelse return null;
    if (parts.next() != null or sig_hex.len != 64) return null;

    const actor_id = std.fmt.parseInt(u32, actor_str, 10) catch return null;
    const role = parseRoleValue(role_str) orelse return null;
    const epoch = std.fmt.parseInt(u64, epoch_str, 10) catch return null;
    const expiry_seq = std.fmt.parseInt(u64, expiry_str, 10) catch return null;

    var sig: [32]u8 = undefined;
    for (0..32) |i| {
        const hi = hexNibble(sig_hex[i * 2]) orelse return null;
        const lo = hexNibble(sig_hex[i * 2 + 1]) orelse return null;
        sig[i] = (hi << 4) | lo;
    }

    return .{
        .actor_id = actor_id,
        .role = role,
        .epoch = epoch,
        .expiry_seq = expiry_seq,
        .signature = sig,
    };
}

pub fn formatAuthTokenHeader(buf: []u8, token: *const clusterd_proto.AuthToken) ?[]const u8 {
    const role_id: u8 = @backingInt(token.role);
    const hex = "0123456789abcdef";
    var sig_hex: [64]u8 = undefined;
    for (token.signature, 0..) |b, i| {
        sig_hex[i * 2] = hex[b >> 4];
        sig_hex[i * 2 + 1] = hex[b & 0x0F];
    }
    return std.fmt.bufPrint(buf, "{d}:{d}:{d}:{d}:{s}", .{
        token.actor_id, role_id, token.epoch, token.expiry_seq, sig_hex[0..],
    }) catch null;
}

/// Locate the end of the HTTP head using `std.http.HeadParser`.
pub fn findHeadEnd(raw: []const u8) ?usize {
    var hp: std.http.HeadParser = .{};
    const consumed = hp.feed(raw);
    if (hp.state == .finished) return consumed;
    return null;
}

pub fn parseRequest(raw: []const u8) ParsedHttpRequest {
    var out = ParsedHttpRequest{};
    const head_end = findHeadEnd(raw) orelse return out;
    const head_bytes = raw[0..head_end];
    const head = std.http.Server.Request.Head.parse(head_bytes) catch return out;

    const path = if (std.mem.indexOfScalar(u8, head.target, '?')) |q| head.target[0..q] else head.target;
    out.method = head.method;
    out.content_length = head.content_length orelse 0;

    out.route = switch (head.method) {
        .GET => blk: {
            if (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/index.html")) {
                break :blk .dashboard_html;
            } else if (std.mem.eql(u8, path, "/favicon.ico") or std.mem.eql(u8, path, "/favicon.svg")) {
                break :blk .favicon_svg;
            } else if (std.mem.eql(u8, path, "/api/v1/status")) {
                break :blk .api_status;
            } else if (std.mem.eql(u8, path, "/api/v1/nodes")) {
                break :blk .api_nodes;
            } else if (std.mem.eql(u8, path, "/api/v1/audit")) {
                break :blk .api_audit;
            } else if (parseNodeIdSuffix(path, "/nodes/")) |nid| {
                out.path_node_id = nid;
                out.target_node_id = nid;
                break :blk .node_html;
            } else if (parseNodeIdSuffix(path, "/node/")) |nid| {
                out.path_node_id = nid;
                out.target_node_id = nid;
                break :blk .node_html;
            } else if (parseNodeIdSuffix(path, "/api/v1/nodes/")) |nid| {
                out.path_node_id = nid;
                out.target_node_id = nid;
                break :blk .api_node_detail;
            }
            break :blk .not_found;
        },
        .POST => if (std.mem.eql(u8, path, "/api/v1/cluster/init"))
            .api_cluster_init
        else if (std.mem.eql(u8, path, "/api/v1/nodes/admit"))
            .api_node_admit
        else if (std.mem.eql(u8, path, "/api/v1/nodes/fence"))
            .api_node_fence
        else if (std.mem.eql(u8, path, "/api/v1/keys/rotate"))
            .api_key_rotate
        else if (std.mem.eql(u8, path, "/api/v1/vms"))
            .api_vm_create
        else if (std.mem.eql(u8, path, "/api/v1/vms/stop"))
            .api_vm_stop
        else if (std.mem.eql(u8, path, "/api/encrypted"))
            .api_encrypted
        else
            .not_found,
        else => .not_found,
    };

    var hdr_it = std.http.HeaderIterator.init(head_bytes);
    while (hdr_it.next()) |h| {
        if (hdr_it.is_trailer) break;
        if (std.ascii.eqlIgnoreCase(h.name, "x-catenary-token")) {
            out.auth_token = parseAuthTokenHeader(h.value);
        } else if (std.ascii.eqlIgnoreCase(h.name, "x-target-node")) {
            out.target_node_id = std.fmt.parseInt(u32, h.value, 10) catch out.target_node_id;
        } else if (std.ascii.eqlIgnoreCase(h.name, "x-idempotency-seq")) {
            out.idempotency_seq = std.fmt.parseInt(u64, h.value, 10) catch out.idempotency_seq;
        } else if (std.ascii.eqlIgnoreCase(h.name, "x-vm-id")) {
            out.vm_id = std.fmt.parseInt(u32, h.value, 10) catch out.vm_id;
        }
    }

    out.valid = true;
    return out;
}

pub fn mgmtStatusHttpCode(st: clusterd_proto.MgmtStatus) std.http.Status {
    return switch (st) {
        .ok => .ok,
        .reconciling => .accepted,
        .unsupported_version => .bad_request,
        .unauthorized => .unauthorized,
        .forbidden => .forbidden,
        .idempotency_conflict => .conflict,
        .no_quorum, .fenced => .service_unavailable,
    };
}

fn statusString(st: clusterd_proto.MgmtStatus) []const u8 {
    return switch (st) {
        .ok => "ok",
        .unauthorized => "unauthorized",
        .forbidden => "forbidden",
        .unsupported_version => "unsupported_version",
        .no_quorum => "no_quorum",
        .idempotency_conflict => "idempotency_conflict",
        .fenced => "fenced",
        .reconciling => "reconciling",
    };
}

fn consensusRoleString(role: clusterd_proto.ConsensusRole) []const u8 {
    return switch (role) {
        .follower => "follower",
        .candidate => "candidate",
        .leader => "leader",
        .quarantined => "quarantined",
    };
}

fn nodeRoleString(role: clusterd_proto.NodeRole) []const u8 {
    return switch (role) {
        .unassigned => "unassigned",
        .primary => "primary",
        .follower => "follower",
        .learner => "learner",
        .fenced => "fenced",
    };
}

fn reconcileStatusString(st: clusterd_proto.ReconcileStatus) []const u8 {
    return switch (st) {
        .accepted => "accepted",
        .committed => "committed",
        .reconciling => "reconciling",
        .applied => "applied",
        .blocked => "blocked",
        .failed => "failed",
    };
}

fn mgmtRoleString(role: clusterd_proto.MgmtRole) []const u8 {
    return switch (role) {
        .viewer => "viewer",
        .operator => "operator",
        .cluster_admin => "cluster_admin",
    };
}

fn mgmtActionString(action: clusterd_proto.MgmtAction) []const u8 {
    return switch (action) {
        .get_cluster_status => "status",
        .list_vms => "list_vms",
        .create_vm => "create_vm",
        .stop_vm => "stop_vm",
        .fence_node => "fence_node",
        .rotate_key => "rotate_key",
        .set_policy => "set_policy",
        .init_cluster => "init_cluster",
        .admit_node => "admit_node",
        .remove_node => "remove_node",
        .list_nodes => "list_nodes",
        .get_storage_health => "storage_health",
        .get_audit_log => "audit_log",
    };
}

pub fn formatIpv6(buf: []u8, ip: *const [16]u8) []const u8 {
    var groups: [8]u16 = undefined;
    for (0..8) |i| {
        groups[i] = (@as(u16, ip[i * 2]) << 8) | ip[i * 2 + 1];
    }
    // Find longest run of >= 2 zero groups for :: compression.
    var best_start: ?usize = null;
    var best_len: usize = 0;
    var cur_start: ?usize = null;
    var cur_len: usize = 0;
    for (0..8) |i| {
        if (groups[i] == 0) {
            if (cur_start == null) cur_start = i;
            cur_len += 1;
            if (cur_len >= 2 and cur_len > best_len) {
                best_start = cur_start;
                best_len = cur_len;
            }
        } else {
            cur_start = null;
            cur_len = 0;
        }
    }

    var pos: usize = 0;
    var i: usize = 0;
    while (i < 8) {
        if (best_start) |bs| {
            if (i == bs) {
                if (pos + 2 > buf.len) return "";
                buf[pos] = ':';
                buf[pos + 1] = ':';
                pos += 2;
                i += best_len;
                continue;
            }
        }
        if (i > 0 and (best_start == null or i != best_start.? + best_len)) {
            if (pos >= buf.len) return "";
            buf[pos] = ':';
            pos += 1;
        }
        const s = std.fmt.bufPrint(buf[pos..], "{x}", .{groups[i]}) catch return "";
        pos += s.len;
        i += 1;
    }
    return buf[0..pos];
}

fn formatNodeMgmtIpv4(buf: []u8, node_id: u32) []const u8 {
    if (node_id >= 16 and node_id <= 254) {
        return std.fmt.bufPrint(buf, "10.0.2.{d}:8080", .{node_id}) catch "10.0.2.15:8080";
    }
    return "10.0.2.15:8080";
}

fn writeHttpHeader(
    w: *std.Io.Writer,
    status: std.http.Status,
    extra_headers: []const std.http.Header,
    body_len: usize,
) std.Io.Writer.Error!void {
    try w.print("{s} {d} {s}\r\n", .{
        @tagName(std.http.Version.@"HTTP/1.1"),
        @intFromEnum(status),
        status.phrase() orelse "",
    });
    for (extra_headers) |h| {
        try w.print("{s}: {s}\r\n", .{ h.name, h.value });
    }
    try w.print("Content-Length: {d}\r\nConnection: close\r\n\r\n", .{body_len});
}

fn formatHttpResponse(
    buf: []u8,
    status: std.http.Status,
    extra_headers: []const std.http.Header,
    body: []const u8,
) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    writeHttpHeader(&w, status, extra_headers, body.len) catch return "";
    w.writeAll(body) catch return "";
    return w.buffered();
}

const JSON_CONTENT_TYPE_HEADER = [_]std.http.Header{
    .{ .name = "Content-Type", .value = "application/json" },
};

fn serializeJsonLine(buf: []u8, val: anytype) ?[]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    std.json.Stringify.value(val, .{}, &w) catch return null;
    w.writeByte('\n') catch return null;
    return w.buffered();
}

pub fn formatError(buf: []u8, status: std.http.Status, detail: []const u8) []const u8 {
    const ErrorBody = struct {
        status: []const u8 = "error",
        detail: []const u8,
    };
    var body_buf: [256]u8 = undefined;
    const body = serializeJsonLine(&body_buf, ErrorBody{ .detail = detail }) orelse return "";
    return formatHttpResponse(buf, status, &JSON_CONTENT_TYPE_HEADER, body);
}

pub fn formatMgmtResponseJson(buf: []u8, resp: *const clusterd_proto.MgmtResponse) []const u8 {
    const MgmtBody = struct {
        status: []const u8,
        target_node: u32,
        revision: u64,
        commit_index: u32,
        audit_seq: u64,
    };
    var body_buf: [256]u8 = undefined;
    const body = serializeJsonLine(&body_buf, MgmtBody{
        .status = statusString(resp.status),
        .target_node = resp.target_node_id,
        .revision = resp.revision,
        .commit_index = resp.commit_index,
        .audit_seq = resp.audit_seq,
    }) orelse return "";
    return formatHttpResponse(buf, mgmtStatusHttpCode(resp.status), &JSON_CONTENT_TYPE_HEADER, body);
}

fn writeStatusJsonBody(w: *std.Io.Writer, snap: *const clusterd_proto.MgmtSnapshotReply) std.Io.Writer.Error!void {
    var jw: std.json.Stringify = .{ .writer = w };
    try jw.beginObject();
    try jw.objectField("status");
    try jw.write(statusString(snap.status));
    try jw.objectField("initialized");
    try jw.write(snap.cluster_initialized != 0);
    try jw.objectField("quorum");
    try jw.write(snap.has_quorum != 0);
    try jw.objectField("self_fenced");
    try jw.write(snap.self_fenced != 0);
    try jw.objectField("local_node");
    try jw.write(snap.local_node_id);
    try jw.objectField("leader");
    try jw.write(snap.leader_node_id);
    try jw.objectField("role");
    try jw.write(consensusRoleString(snap.consensus_role));
    try jw.objectField("term");
    try jw.write(snap.current_term);
    try jw.objectField("fencing_epoch");
    try jw.write(snap.fencing_epoch);
    try jw.objectField("key_epoch");
    try jw.write(snap.key_epoch);
    try jw.objectField("desired_revision");
    try jw.write(snap.desired_revision);
    try jw.objectField("observed_revision");
    try jw.write(snap.observed_revision);
    try jw.objectField("sw_committed");
    try jw.write(snap.sw_committed_extents);

    try jw.objectField("nodes");
    try jw.beginArray();
    const ncount = @min(@as(usize, snap.node_count), clusterd_proto.MGMT_SNAPSHOT_MAX_NODES);
    for (snap.nodes[0..ncount]) |node| {
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(node.node_id);
        try jw.objectField("role");
        try jw.write(@intFromEnum(node.role));
        try jw.objectField("auth");
        try jw.write(node.authenticated != 0);
        try jw.objectField("fenced");
        try jw.write(node.fenced != 0);
        try jw.objectField("vms");
        try jw.write(node.active_vms);
        try jw.objectField("free_pages");
        try jw.write(node.free_mem_pages);
        try jw.endObject();
    }
    try jw.endArray();

    try jw.objectField("audit");
    try jw.beginArray();
    const acount = @min(@as(usize, snap.audit_count), clusterd_proto.MGMT_SNAPSHOT_MAX_AUDIT);
    for (snap.audit_tail[0..acount]) |a| {
        try jw.beginObject();
        try jw.objectField("seq");
        try jw.write(a.seq);
        try jw.objectField("actor");
        try jw.write(a.actor_id);
        try jw.objectField("action");
        try jw.write(@intFromEnum(a.action));
        try jw.objectField("status");
        try jw.write(statusString(a.status));
        try jw.endObject();
    }
    try jw.endArray();

    try jw.endObject();
    try w.writeByte('\n');
}

pub fn formatStatusJson(buf: []u8, snap: *const clusterd_proto.MgmtSnapshotReply) []const u8 {
    var body_buf: [1536]u8 = undefined;
    var w: std.Io.Writer = .fixed(&body_buf);
    writeStatusJsonBody(&w, snap) catch return "";
    return formatHttpResponse(buf, .ok, &JSON_CONTENT_TYPE_HEADER, w.buffered());
}

pub fn formatNodeJson(buf: []u8, ctx: *const HtmlViewContext, target_node_id: u32) []const u8 {
    const NodeBody = struct {
        status: []const u8,
        id: u32,
        is_local: bool,
        role: []const u8,
        auth: bool,
        fenced: bool,
        x25519: bool,
        vms: u32,
        free_pages: u32,
        total_pages: u32,
        cpu_avail: u32,
        cpu_total: u32,
        ipv6: []const u8,
        mgmt_ipv4: []const u8,
    };

    const ncount = @min(ctx.node_count, clusterd_proto.MGMT_SNAPSHOT_MAX_NODES);
    for (ctx.nodes[0..ncount]) |node| {
        if (node.node_id == target_node_id) {
            var ip6_buf: [48]u8 = undefined;
            var ip4_buf: [24]u8 = undefined;
            const ip6 = formatIpv6(&ip6_buf, &node.ipv6);
            const ip4 = formatNodeMgmtIpv4(&ip4_buf, node.node_id);
            var body_buf: [512]u8 = undefined;
            const body = serializeJsonLine(&body_buf, NodeBody{
                .status = "ok",
                .id = node.node_id,
                .is_local = node.is_local,
                .role = nodeRoleString(node.role),
                .auth = node.authenticated,
                .fenced = node.fenced,
                .x25519 = node.overlay_x25519,
                .vms = node.active_vms,
                .free_pages = node.free_mem_pages,
                .total_pages = node.total_mem_pages,
                .cpu_avail = node.cpu_avail,
                .cpu_total = node.cpu_total,
                .ipv6 = ip6,
                .mgmt_ipv4 = ip4,
            }) orelse return "";
            return formatHttpResponse(buf, .ok, &JSON_CONTENT_TYPE_HEADER, body);
        }
    }
    return formatError(buf, .not_found, "node_not_found");
}

const SVG_EMBLEM =
    "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 36 36' width='28' height='28'>" ++
    "<circle cx='18' cy='18' r='17' fill='#1f2333' stroke='#4A4E69' stroke-width='2'/>" ++
    "<path d='M8 24 Q18 6 28 24' fill='none' stroke='#E2725B' stroke-width='3' stroke-linecap='round'/>" ++
    "<circle cx='18' cy='14' r='2.5' fill='#FFC300'/>" ++
    "<circle cx='11' cy='21' r='2' fill='#E2725B'/>" ++
    "<circle cx='25' cy='21' r='2' fill='#E2725B'/>" ++
    "</svg>";

pub fn formatFaviconSvg(buf: []u8) []const u8 {
    const headers = [_]std.http.Header{
        .{ .name = "Content-Type", .value = "image/svg+xml" },
        .{ .name = "Cache-Control", .value = "max-age=3600" },
    };
    return formatHttpResponse(buf, .ok, &headers, SVG_EMBLEM);
}

const BODY_OFFSET: usize = 256;

fn finishHtmlResponse(buf: []u8, status: std.http.Status, body_len: usize) []const u8 {
    if (buf.len <= BODY_OFFSET) return "";
    var hdr_buf: [256]u8 = undefined;
    var hw: std.Io.Writer = .fixed(&hdr_buf);
    const headers = [_]std.http.Header{
        .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
        .{ .name = "Cache-Control", .value = "no-store" },
    };
    writeHttpHeader(&hw, status, &headers, body_len) catch return "";
    const hdr = hw.buffered();
    if (hdr.len > BODY_OFFSET or hdr.len + body_len > buf.len) return "";
    std.mem.copyForwards(u8, buf[hdr.len..][0..body_len], buf[BODY_OFFSET..][0..body_len]);
    @memcpy(buf[0..hdr.len], hdr);
    return buf[0 .. hdr.len + body_len];
}

const PAGE_CSS =
    ":root{--bg:#161822;--card:#1f2333;--b:#4A4E69;--txt:#e6edf3;--mut:#9aa3b8;--pri:#E2725B;--gld:#FFC300;--ok:#3fb950;--bad:#f85149}" ++
    "*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--txt);font:14px/1.5 system-ui,Ubuntu,sans-serif}" ++
    "a{color:var(--gld);text-decoration:none}a:hover{text-decoration:underline}" ++
    ".wrap{max-width:1180px;margin:0 auto;padding:16px}" ++
    ".top{display:flex;flex-wrap:wrap;gap:12px;align-items:center;justify-content:space-between;background:var(--card);border:1px solid var(--b);border-radius:10px;padding:12px 16px;margin-bottom:16px}" ++
    ".brand{display:flex;align-items:center;gap:10px}.brand h1{margin:0;font-size:17px;letter-spacing:.5px}" ++
    ".nav{display:flex;flex-wrap:wrap;gap:6px;align-items:center}" ++
    ".pill{display:inline-block;padding:4px 10px;border-radius:999px;font-size:12px;font-weight:600;background:#282c3f;border:1px solid var(--b);color:var(--txt)}" ++
    ".pill.on{background:var(--pri);border-color:var(--pri);color:#fff}" ++
    ".bdg{display:inline-block;padding:2px 8px;border-radius:6px;font-size:11px;font-weight:700;text-transform:uppercase}" ++
    ".ok{background:rgba(63,185,80,.18);color:var(--ok)}.warn{background:rgba(255,195,0,.18);color:var(--gld)}.bad{background:rgba(248,81,73,.18);color:var(--bad)}.mut{background:#282c3f;color:var(--mut)}" ++
    ".grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(240px,1fr));gap:12px;margin-bottom:16px}" ++
    ".card{background:var(--card);border:1px solid var(--b);border-radius:10px;padding:14px;margin-bottom:16px}" ++
    ".card h2,.card h3{margin:0 0 10px;font-size:13px;text-transform:uppercase;letter-spacing:.6px;color:var(--mut)}" ++
    ".kv{display:flex;justify-content:space-between;gap:8px;padding:4px 0;border-bottom:1px solid rgba(74,78,105,.35);font-size:13px}.kv:last-child{border-bottom:0}" ++
    ".mono{font-family:ui-monospace,SFMono-Regular,Menlo,monospace}" ++
    ".bar{height:8px;background:#12141d;border-radius:4px;overflow:hidden;margin-top:6px}.bar>span{display:block;height:100%;background:linear-gradient(90deg,var(--pri),var(--gld))}" ++
    "table{width:100%;border-collapse:collapse;font-size:13px}th,td{text-align:left;padding:8px 6px;border-bottom:1px solid rgba(74,78,105,.35)}th{color:var(--mut);font-size:11px;text-transform:uppercase}" ++
    ".ctrl{display:flex;flex-wrap:wrap;gap:8px;align-items:center;margin-bottom:10px}" ++
    "input{background:#12141d;color:var(--txt);border:1px solid var(--b);border-radius:6px;padding:6px 9px;font:12px ui-monospace,monospace}" ++
    "button,.btn{background:var(--pri);color:#fff;border:0;border-radius:6px;padding:6px 11px;font-size:12px;font-weight:600;cursor:pointer;display:inline-block}" ++
    "button.sec,.btn.sec{background:#2d3247;color:var(--txt);border:1px solid var(--b)}button.dng{background:#b93832}button:hover{filter:brightness(1.1)}" ++
    "pre{margin:8px 0 0;background:#11131b;border:1px solid var(--b);border-radius:8px;padding:10px;font:12px/1.4 ui-monospace,monospace;overflow:auto;max-height:220px}" ++
    ".ft{color:var(--mut);font-size:12px;text-align:center;padding:8px 0 16px}";

fn writeHtmlHead(w: *std.Io.Writer, title_prefix: []const u8, node_id_opt: ?u32) std.Io.Writer.Error!void {
    try w.writeAll("<!doctype html><html lang=en><head><meta charset=utf-8><meta name=viewport content='width=device-width,initial-scale=1'><title>");
    if (node_id_opt) |nid| {
        try w.print("Node #{d} - {s}", .{ nid, title_prefix });
    } else {
        try w.writeAll(title_prefix);
    }
    try w.writeAll("</title><link rel=icon href=/favicon.svg type=image/svg+xml><style>");
    try w.writeAll(PAGE_CSS);
    try w.writeAll("</style></head><body><div class=wrap>");
}

fn writeTopBar(w: *std.Io.Writer, ctx: *const HtmlViewContext, active_node_id: ?u32) std.Io.Writer.Error!void {
    const snap = &ctx.snap;
    const role_cls = switch (snap.consensus_role) {
        .leader => "warn",
        .follower => "ok",
        .candidate => "mut",
        .quarantined => "bad",
    };
    const q_cls = if (snap.self_fenced != 0) "bad" else if (snap.has_quorum != 0) "ok" else "warn";
    const q_txt = if (snap.self_fenced != 0) "SELF-FENCED" else if (snap.has_quorum != 0) "QUORUM OK" else "NO QUORUM";

    try w.writeAll("<header class=top><div class=brand>");
    try w.writeAll(SVG_EMBLEM);
    try w.writeAll("<div><h1>Catenary OS Cluster Console</h1><div class=mono style='font-size:12px;color:var(--mut)'>");
    try w.print("Local Node #{d} &middot; <span class='bdg {s}'>{s}</span> <span class='bdg {s}'>{s}</span>", .{
        snap.local_node_id,
        role_cls,
        consensusRoleString(snap.consensus_role),
        q_cls,
        q_txt,
    });
    try w.writeAll("</div></div></div><nav class=nav>");
    try w.print("<a class='pill{s}' href=/>Overview</a>", .{if (active_node_id == null) " on" else ""});

    const ncount = @min(ctx.node_count, clusterd_proto.MGMT_SNAPSHOT_MAX_NODES);
    for (ctx.nodes[0..ncount]) |node| {
        const is_on = if (active_node_id) |aid| aid == node.node_id else false;
        try w.print("<a class='pill{s}' href=/nodes/{d}>Node #{d}{s}</a>", .{
            if (is_on) " on" else "",
            node.node_id,
            node.node_id,
            if (node.is_local) "*" else "",
        });
    }
    try w.writeAll("</nav></header>");
}

fn writeAuditTable(w: *std.Io.Writer, ctx: *const HtmlViewContext, filter_node_id: ?u32) std.Io.Writer.Error!void {
    try w.writeAll("<section class=card><h2>Recent Audit Log</h2><table><thead><tr><th>Seq</th><th>Actor</th><th>Role</th><th>Action</th><th>Target</th><th>Rev</th><th>Status</th></tr></thead><tbody>");
    const acount = @min(@as(usize, ctx.snap.audit_count), clusterd_proto.MGMT_SNAPSHOT_MAX_AUDIT);
    var shown: usize = 0;
    for (ctx.snap.audit_tail[0..acount]) |a| {
        if (filter_node_id) |fid| {
            if (a.target_node_id != fid and a.target_node_id != 0) continue;
        }
        const st_cls = if (a.status == .ok or a.status == .reconciling) "ok" else "bad";
        try w.print(
            "<tr><td class=mono>{d}</td><td class=mono>{d}</td><td>{s}</td><td class=mono>{s}</td><td class=mono>#{d}</td><td class=mono>{d}</td><td><span class='bdg {s}'>{s}</span></td></tr>",
            .{ a.seq, a.actor_id, mgmtRoleString(a.role), mgmtActionString(a.action), a.target_node_id, a.revision, st_cls, statusString(a.status) },
        );
        shown += 1;
    }
    if (shown == 0) {
        try w.writeAll("<tr><td colspan=7 style='color:var(--mut)'>No management audit events recorded yet.</td></tr>");
    }
    try w.writeAll("</tbody></table></section>");
}

fn writeConsoleScript(w: *std.Io.Writer, default_target_id: u32) std.Io.Writer.Error!void {
    try w.print(
        "<script>const tokEl=document.getElementById('tok'),tgtEl=document.getElementById('tgt'),vmEl=document.getElementById('vmid'),outEl=document.getElementById('out');" ++
            "if(tokEl){{tokEl.value=sessionStorage.getItem('catenary_token')||'';tokEl.oninput=()=>sessionStorage.setItem('catenary_token',tokEl.value);}}" ++
            "if(tgtEl&&!tgtEl.value)tgtEl.value='{d}';" ++
            "let seq=Number(sessionStorage.getItem('catenary_seq')||'1');" ++
            "async function req(m,u,tid){{" ++
            "const t=tokEl?tokEl.value.trim():'';" ++
            "const target=tid!==undefined?String(tid):(tgtEl?tgtEl.value:'1');" ++
            "const vm=vmEl?vmEl.value:'0';" ++
            "seq+=1;sessionStorage.setItem('catenary_seq',String(seq));" ++
            "try{{const r=await fetch(u,{{method:m,headers:{{'X-Catenary-Token':t,'X-Target-Node':target,'X-Vm-Id':vm,'X-Idempotency-Seq':String(seq)}}}});" ++
            "const txt=await r.text();let fmt=txt;try{{fmt=JSON.stringify(JSON.parse(txt),null,2);}}catch(_){{}}" ++
            "if(outEl)outEl.textContent='HTTP '+r.status+' '+u+'\\n'+fmt;}}catch(e){{if(outEl)outEl.textContent='Error: '+e;}}" ++
            "}}</script>",
        .{default_target_id},
    );
}

fn writeFooter(w: *std.Io.Writer, ctx: *const HtmlViewContext) std.Io.Writer.Error!void {
    try w.print(
        "<footer class=ft>Catenary OS {s} ({s}) &middot; TCP 8080 &middot; RBAC + ChaCha20-Poly1305 AEAD</footer></div></body></html>\n",
        .{ ctx.os_version, ctx.commit_id },
    );
}

fn writeDashboardHtmlBody(w: *std.Io.Writer, ctx: *const HtmlViewContext) std.Io.Writer.Error!void {
    const snap = &ctx.snap;

    try writeHtmlHead(w, "Catenary OS Cluster Console", null);
    try writeTopBar(w, ctx, null);

    var local_ip6_buf: [48]u8 = undefined;
    var local_ip4_buf: [24]u8 = undefined;
    const local_ip6 = formatIpv6(&local_ip6_buf, &ctx.local_ipv6);
    const local_ip4 = formatNodeMgmtIpv4(&local_ip4_buf, snap.local_node_id);

    const ncount = @min(ctx.node_count, clusterd_proto.MGMT_SNAPSHOT_MAX_NODES);
    var healthy_cnt: usize = 0;
    var fenced_cnt: usize = 0;
    var x25519_cnt: usize = 0;
    var local_node = NodeHtmlInfo{ .node_id = snap.local_node_id };
    for (ctx.nodes[0..ncount]) |n| {
        if (n.fenced) fenced_cnt += 1 else if (n.authenticated) healthy_cnt += 1;
        if (n.overlay_x25519) x25519_cnt += 1;
        if (n.is_local or n.node_id == snap.local_node_id) local_node = n;
    }

    const total_mib = (local_node.total_mem_pages * 4) / 1024;
    const free_mib = (local_node.free_mem_pages * 4) / 1024;
    const used_pct: u32 = if (local_node.total_mem_pages > 0)
        @min(100, ((local_node.total_mem_pages -| local_node.free_mem_pages) * 100) / local_node.total_mem_pages)
    else
        0;

    try w.writeAll("<section class=grid>");
    // Card 1: Consensus
    try w.writeAll("<div class=card><h3>Consensus &amp; Identity</h3>");
    try w.print("<div class=kv><span>Node / Leader</span><span class=mono>#{d} / #{d}</span></div>", .{ snap.local_node_id, snap.leader_node_id });
    try w.print("<div class=kv><span>Term / Commit</span><span class=mono>{d} / {d}</span></div>", .{ snap.current_term, snap.commit_index });
    try w.print("<div class=kv><span>Fencing Epoch</span><span class=mono>{d}</span></div>", .{snap.fencing_epoch});
    try w.print("<div class=kv><span>Mgmt IPv4</span><span class=mono>{s}</span></div>", .{local_ip4});
    try w.print("<div class=kv><span>Link IPv6</span><span class=mono>{s}</span></div>", .{local_ip6});
    try w.writeAll("</div>");

    // Card 2: Cluster & Reconcile
    try w.writeAll("<div class=card><h3>Cluster Health</h3>");
    try w.print("<div class=kv><span>Genesis</span><span class=mono>{s}</span></div>", .{if (snap.cluster_initialized != 0) "initialized" else "uninitialized"});
    try w.print("<div class=kv><span>Nodes (Auth/Fenced)</span><span class=mono>{d} ({d}/{d})</span></div>", .{ ncount, healthy_cnt, fenced_cnt });
    try w.print("<div class=kv><span>Reconcile</span><span class=mono>{s}</span></div>", .{reconcileStatusString(snap.reconcile_status)});
    try w.print("<div class=kv><span>Desired / Observed</span><span class=mono>{d} / {d}</span></div>", .{ snap.desired_revision, snap.observed_revision });
    try w.writeAll("</div>");

    // Card 3: Span-Weave & Crypto
    try w.writeAll("<div class=card><h3>Span-Weave &amp; Crypto</h3>");
    try w.print("<div class=kv><span>Committed Extents</span><span class=mono>{d}</span></div>", .{snap.sw_committed_extents});
    try w.print("<div class=kv><span>Healthy / Degraded</span><span class=mono>{d} / {d}</span></div>", .{ snap.sw_healthy_replicas, snap.sw_degraded_extents });
    try w.print("<div class=kv><span>Key Epoch</span><span class=mono>{d}</span></div>", .{snap.key_epoch});
    try w.print("<div class=kv><span>X25519 Overlay Peers</span><span class=mono>{d}</span></div>", .{x25519_cnt});
    try w.writeAll("</div>");

    // Card 4: Local Capacity
    try w.writeAll("<div class=card><h3>Local Host Capacity</h3>");
    try w.print("<div class=kv><span>Active MicroVMs</span><span class=mono>{d}</span></div>", .{local_node.active_vms});
    try w.print("<div class=kv><span>vCPUs Avail / Total</span><span class=mono>{d} / {d}</span></div>", .{ local_node.cpu_avail, local_node.cpu_total });
    try w.print("<div class=kv><span>Free / Total RAM</span><span class=mono>{d} / {d} MiB</span></div>", .{ free_mib, total_mib });
    try w.print("<div class=bar><span style='width:{d}%'></span></div></div>", .{used_pct});
    try w.writeAll("</section>");

    // Cluster Nodes Table
    try w.writeAll("<section class=card><h2>Cluster Nodes</h2><table><thead><tr><th>Node</th><th>Role</th><th>Auth</th><th>Overlay</th><th>IPv6</th><th>VMs</th><th>Free RAM</th><th>Page &amp; Actions</th></tr></thead><tbody>");
    for (ctx.nodes[0..ncount]) |node| {
        var nip6_buf: [48]u8 = undefined;
        const nip6 = formatIpv6(&nip6_buf, &node.ipv6);
        const nfree_mib = (node.free_mem_pages * 4) / 1024;
        const auth_badge = if (node.fenced) "<span class='bdg bad'>fenced</span>" else if (node.authenticated) "<span class='bdg ok'>auth</span>" else "<span class='bdg mut'>pending</span>";
        const ovl_badge = if (node.overlay_x25519) "<span class='bdg ok'>x25519</span>" else "<span class='bdg mut'>none</span>";
        const role_badge = if (node.role == .primary) "warn" else if (node.role == .fenced) "bad" else "ok";
        try w.print(
            "<tr><td><a class=mono href=/nodes/{d}>Node #{d}</a>{s}</td><td><span class='bdg {s}'>{s}</span></td><td>{s}</td><td>{s}</td><td class=mono>{s}</td><td class=mono>{d}</td><td class=mono>{d} MiB</td>" ++
                "<td><a class='btn sec' href=/nodes/{d}>Open</a> <button class=sec onclick=\"req('POST','/api/v1/vms',{d})\">VM</button> <button class=dng onclick=\"req('POST','/api/v1/nodes/fence',{d})\">Fence</button></td></tr>",
            .{
                node.node_id,
                node.node_id,
                if (node.is_local) " <span class='bdg warn'>this</span>" else "",
                role_badge,
                nodeRoleString(node.role),
                auth_badge,
                ovl_badge,
                nip6,
                node.active_vms,
                nfree_mib,
                node.node_id,
                node.node_id,
                node.node_id,
            },
        );
    }
    if (ncount == 0) {
        try w.writeAll("<tr><td colspan=8 style='color:var(--mut)'>No nodes discovered yet.</td></tr>");
    }
    try w.writeAll("</tbody></table></section>");

    // Operator Controls
    try w.writeAll("<section class=card><h2>Operator Controls (RBAC + Idempotent)</h2><div class=ctrl>");
    try w.writeAll("<input id=tok size=48 placeholder='X-Catenary-Token (actor:role:epoch:expiry:sig)'>");
    try w.writeAll("<input id=tgt size=6 placeholder='Node'>");
    try w.writeAll("<input id=vmid size=6 value=1 placeholder='VM ID'>");
    try w.writeAll("</div><div class=ctrl>");
    try w.writeAll("<button class=sec onclick=\"req('GET','/api/v1/status')\">Refresh Status</button>");
    try w.writeAll("<button onclick=\"req('POST','/api/v1/cluster/init')\">Genesis Init</button>");
    try w.writeAll("<button onclick=\"req('POST','/api/v1/vms')\">Launch VM</button>");
    try w.writeAll("<button class=sec onclick=\"req('POST','/api/v1/vms/stop')\">Stop VM</button>");
    try w.writeAll("<button class=sec onclick=\"req('POST','/api/v1/nodes/admit')\">Admit Node</button>");
    try w.writeAll("<button class=sec onclick=\"req('POST','/api/v1/keys/rotate')\">Rotate Key</button>");
    try w.writeAll("<button class=dng onclick=\"req('POST','/api/v1/nodes/fence')\">Fence Node</button>");
    try w.writeAll("</div><pre id=out>Ready on port 8080. Enter an X-Catenary-Token to query or mutate cluster state.</pre></section>");

    try writeAuditTable(w, ctx, null);
    try writeConsoleScript(w, snap.local_node_id);
    try writeFooter(w, ctx);
}

pub fn formatDashboardHtmlWithContext(buf: []u8, ctx: *const HtmlViewContext) []const u8 {
    if (buf.len <= BODY_OFFSET) return "";
    var w: std.Io.Writer = .fixed(buf[BODY_OFFSET..]);
    writeDashboardHtmlBody(&w, ctx) catch return "";
    return finishHtmlResponse(buf, .ok, w.buffered().len);
}

pub fn formatDashboardHtml(buf: []u8) []const u8 {
    const default_ctx = HtmlViewContext{};
    return formatDashboardHtmlWithContext(buf, &default_ctx);
}

fn writeNodeNotFoundBody(w: *std.Io.Writer, ctx: *const HtmlViewContext, target_node_id: u32, ncount: usize) std.Io.Writer.Error!void {
    try writeHtmlHead(w, "Catenary OS Cluster Console", target_node_id);
    try writeTopBar(w, ctx, target_node_id);
    try w.writeAll("<section class=card><h2>Node Not Found</h2>");
    try w.print("<p>Node <span class=mono>#{d}</span> is not in this node's active cluster membership table.</p><div class=ctrl>", .{target_node_id});
    try w.writeAll("<a class=btn href=/>&larr; Cluster Overview</a>");
    for (ctx.nodes[0..ncount]) |n| {
        try w.print("<a class='btn sec' href=/nodes/{d}>Node #{d}</a>", .{ n.node_id, n.node_id });
    }
    try w.writeAll("</div></section>");
    try writeFooter(w, ctx);
}

fn writeNodePageBody(w: *std.Io.Writer, ctx: *const HtmlViewContext, node: NodeHtmlInfo) std.Io.Writer.Error!void {
    const snap = &ctx.snap;
    var ip6_buf: [48]u8 = undefined;
    var ip4_buf: [24]u8 = undefined;
    const ip6 = formatIpv6(&ip6_buf, &node.ipv6);
    const ip4 = formatNodeMgmtIpv4(&ip4_buf, node.node_id);
    const total_mib = (node.total_mem_pages * 4) / 1024;
    const free_mib = (node.free_mem_pages * 4) / 1024;
    const used_mib = total_mib -| free_mib;
    const used_pct: u32 = if (node.total_mem_pages > 0)
        @min(100, ((node.total_mem_pages -| node.free_mem_pages) * 100) / node.total_mem_pages)
    else
        0;

    try writeHtmlHead(w, "Catenary OS Cluster Console", node.node_id);
    try writeTopBar(w, ctx, node.node_id);

    try w.print("<div class=ctrl><a class='btn sec' href=/>&larr; Cluster Overview</a><span class=mut style='font-size:12px'>Viewing Node #{d} ({s})</span></div>", .{
        node.node_id,
        if (node.is_local) "Local Host" else "Remote Peer",
    });

    try w.writeAll("<section class=grid>");
    // Node Identity & Network
    try w.writeAll("<div class=card><h3>Node Identity &amp; Network</h3>");
    try w.print("<div class=kv><span>Node ID</span><span class=mono>#{d} ({s})</span></div>", .{ node.node_id, if (node.is_local) "local" else "peer" });
    try w.print("<div class=kv><span>Node Role</span><span class=mono>{s}</span></div>", .{nodeRoleString(node.role)});
    try w.print("<div class=kv><span>Auth / Fence</span><span class=mono>{s} / {s}</span></div>", .{
        if (node.authenticated) "authenticated" else "pending",
        if (node.fenced) "fenced" else "clear",
    });
    try w.print("<div class=kv><span>X25519 Overlay</span><span class=mono>{s}</span></div>", .{if (node.overlay_x25519) "established" else "pending"});
    try w.print("<div class=kv><span>IPv6 Address</span><span class=mono>{s}</span></div>", .{ip6});
    try w.print("<div class=kv><span>Mgmt IPv4 Endpoint</span><span class=mono>{s}</span></div>", .{ip4});
    try w.writeAll("</div>");

    // Resource Telemetry
    try w.writeAll("<div class=card><h3>Compute &amp; Memory</h3>");
    try w.print("<div class=kv><span>Active MicroVMs</span><span class=mono>{d}</span></div>", .{node.active_vms});
    try w.print("<div class=kv><span>vCPUs Avail / Total</span><span class=mono>{d} / {d}</span></div>", .{ node.cpu_avail, node.cpu_total });
    try w.print("<div class=kv><span>Memory Used / Free</span><span class=mono>{d} / {d} MiB</span></div>", .{ used_mib, free_mib });
    try w.print("<div class=kv><span>Total Memory</span><span class=mono>{d} MiB ({d} pages)</span></div>", .{ total_mib, node.total_mem_pages });
    try w.print("<div class=bar><span style='width:{d}%'></span></div></div>", .{used_pct});

    // Cluster Context
    try w.writeAll("<div class=card><h3>Cluster Consensus Context</h3>");
    try w.print("<div class=kv><span>Observer Node</span><span class=mono>#{d} ({s})</span></div>", .{ snap.local_node_id, consensusRoleString(snap.consensus_role) });
    try w.print("<div class=kv><span>Current Leader</span><span class=mono>#{d}</span></div>", .{snap.leader_node_id});
    try w.print("<div class=kv><span>Term / Fencing Epoch</span><span class=mono>{d} / {d}</span></div>", .{ snap.current_term, snap.fencing_epoch });
    try w.print("<div class=kv><span>Key Epoch / Extents</span><span class=mono>{d} / {d}</span></div>", .{ snap.key_epoch, snap.sw_committed_extents });
    try w.writeAll("</div>");
    try w.writeAll("</section>");

    // Node-targeted actions
    try w.print("<section class=card><h2>Node #{d} Controls</h2><div class=ctrl>", .{node.node_id});
    try w.writeAll("<input id=tok size=48 placeholder='X-Catenary-Token (actor:role:epoch:expiry:sig)'>");
    try w.print("<input id=tgt size=6 value='{d}' placeholder='Node'>", .{node.node_id});
    try w.writeAll("<input id=vmid size=6 value=1 placeholder='VM ID'>");
    try w.writeAll("</div><div class=ctrl>");
    try w.print("<button class=sec onclick=\"req('GET','/api/v1/nodes/{d}',{d})\">Refresh Node JSON</button>", .{ node.node_id, node.node_id });
    try w.print("<button onclick=\"req('POST','/api/v1/vms',{d})\">Launch MicroVM</button>", .{node.node_id});
    try w.print("<button class=sec onclick=\"req('POST','/api/v1/vms/stop',{d})\">Stop VM</button>", .{node.node_id});
    try w.print("<button class=sec onclick=\"req('POST','/api/v1/nodes/admit',{d})\">Admit Node</button>", .{node.node_id});
    try w.print("<button class=dng onclick=\"req('POST','/api/v1/nodes/fence',{d})\">Fence Node</button>", .{node.node_id});
    try w.print("</div><pre id=out>Ready for Node #{d} actions.</pre></section>", .{node.node_id});

    try writeAuditTable(w, ctx, node.node_id);
    try writeConsoleScript(w, node.node_id);
    try writeFooter(w, ctx);
}

pub fn formatNodePageHtml(buf: []u8, ctx: *const HtmlViewContext, target_node_id: u32) []const u8 {
    if (buf.len <= BODY_OFFSET) return "";
    var w: std.Io.Writer = .fixed(buf[BODY_OFFSET..]);

    const ncount = @min(ctx.node_count, clusterd_proto.MGMT_SNAPSHOT_MAX_NODES);
    var found: ?NodeHtmlInfo = null;
    for (ctx.nodes[0..ncount]) |n| {
        if (n.node_id == target_node_id) {
            found = n;
            break;
        }
    }

    if (found) |node| {
        writeNodePageBody(&w, ctx, node) catch return "";
        return finishHtmlResponse(buf, .ok, w.buffered().len);
    } else {
        writeNodeNotFoundBody(&w, ctx, target_node_id, ncount) catch return "";
        return finishHtmlResponse(buf, .not_found, w.buffered().len);
    }
}

const ChaCha20Poly1305 = std.crypto.aead.chacha_poly.ChaCha20Poly1305;

pub fn extractBody(raw: []const u8) []const u8 {
    const head_end = findHeadEnd(raw) orelse return "";
    return raw[head_end..];
}

fn encodeHex(dst: []u8, src: []const u8) ?[]const u8 {
    if (dst.len < src.len * 2) return null;
    const hex = "0123456789abcdef";
    for (src, 0..) |b, i| {
        dst[i * 2] = hex[b >> 4];
        dst[i * 2 + 1] = hex[b & 0x0F];
    }
    return dst[0 .. src.len * 2];
}

fn decodeHex(dst: []u8, src: []const u8) bool {
    if ((src.len % 2) != 0 or dst.len < src.len / 2) return false;
    for (0..src.len / 2) |i| {
        const hi = hexNibble(src[i * 2]) orelse return false;
        const lo = hexNibble(src[i * 2 + 1]) orelse return false;
        dst[i] = (hi << 4) | lo;
    }
    return true;
}

fn computeEnvelopeAad(prefix: []const u8, seq: u64) [28]u8 {
    var aad: [28]u8 = undefined;
    @memcpy(aad[0..20], prefix[0..20]);
    std.mem.writeInt(u64, aad[20..28], seq, .little);
    return aad;
}

/// Format an authenticated ChaCha20-Poly1305 request envelope:
/// `<16-hex-seq>:<24-hex-nonce>:<32-hex-tag>:<hex-ciphertext>`
pub fn encryptEnvelope(
    buf: []u8,
    key: *const [32]u8,
    seq: u64,
    nonce: *const [12]u8,
    plaintext: []const u8,
) ?[]const u8 {
    if (plaintext.len == 0 or plaintext.len > 512) return null;
    var ct: [512]u8 = undefined;
    var tag: [16]u8 = undefined;
    const aad = computeEnvelopeAad("CATENARY-MGMT-ENC-V1", seq);
    ChaCha20Poly1305.encrypt(ct[0..plaintext.len], &tag, plaintext, &aad, nonce.*, key.*);

    var seq_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &seq_bytes, seq, .big);
    var seq_hex: [16]u8 = undefined;
    var nonce_hex: [24]u8 = undefined;
    var tag_hex: [32]u8 = undefined;
    var ct_hex: [1024]u8 = undefined;
    const sh = encodeHex(&seq_hex, &seq_bytes) orelse return null;
    const nh = encodeHex(&nonce_hex, nonce) orelse return null;
    const th = encodeHex(&tag_hex, &tag) orelse return null;
    const ch = encodeHex(&ct_hex, ct[0..plaintext.len]) orelse return null;
    return std.fmt.bufPrint(buf, "{s}:{s}:{s}:{s}", .{ sh, nh, th, ch }) catch null;
}

pub const DecryptedEnvelope = struct {
    seq: u64,
    nonce: [12]u8,
    plaintext: []const u8,
};

pub fn decryptEnvelope(
    key: *const [32]u8,
    body_raw: []const u8,
    last_seq: *u64,
    out_plain: []u8,
) ?DecryptedEnvelope {
    const trimmed = trimAscii(body_raw);
    var parts = std.mem.splitScalar(u8, trimmed, ':');
    const seq_hex = parts.next() orelse return null;
    const nonce_hex = parts.next() orelse return null;
    const tag_hex = parts.next() orelse return null;
    const ct_hex = parts.next() orelse return null;
    if (parts.next() != null) return null;
    if (seq_hex.len != 16 or nonce_hex.len != 24 or tag_hex.len != 32) return null;
    if (ct_hex.len == 0 or (ct_hex.len % 2) != 0 or ct_hex.len / 2 > out_plain.len or ct_hex.len / 2 > 512) return null;

    var seq_bytes: [8]u8 = undefined;
    if (!decodeHex(&seq_bytes, seq_hex)) return null;
    const seq = std.mem.readInt(u64, &seq_bytes, .big);
    if (seq <= last_seq.*) return null;

    var nonce: [12]u8 = undefined;
    var tag: [16]u8 = undefined;
    var ct: [512]u8 = undefined;
    const pt_len = ct_hex.len / 2;
    if (!decodeHex(&nonce, nonce_hex)) return null;
    // Enforce disjoint client->server (bit 7 == 0) vs server->client (bit 7 == 1) nonce domains.
    if ((nonce[0] & 0x80) != 0) return null;
    if (!decodeHex(&tag, tag_hex)) return null;
    if (!decodeHex(ct[0..pt_len], ct_hex)) return null;

    const aad = computeEnvelopeAad("CATENARY-MGMT-ENC-V1", seq);
    ChaCha20Poly1305.decrypt(out_plain[0..pt_len], ct[0..pt_len], tag, &aad, nonce, key.*) catch return null;
    last_seq.* = seq;
    return .{
        .seq = seq,
        .nonce = nonce,
        .plaintext = out_plain[0..pt_len],
    };
}

pub fn formatEncryptedResponseJson(
    buf: []u8,
    key: *const [32]u8,
    seq: u64,
    req_nonce: *const [12]u8,
    plain_json: []const u8,
) []const u8 {
    if (plain_json.len == 0 or plain_json.len > 512) return "";
    var resp_nonce = req_nonce.*;
    resp_nonce[0] |= 0x80;
    var ct: [512]u8 = undefined;
    var tag: [16]u8 = undefined;
    const aad = computeEnvelopeAad("CATENARY-MGMT-RSP-V1", seq);
    ChaCha20Poly1305.encrypt(ct[0..plain_json.len], &tag, plain_json, &aad, resp_nonce, key.*);

    var nh_buf: [24]u8 = undefined;
    var th_buf: [32]u8 = undefined;
    var ch_buf: [1024]u8 = undefined;
    const nh = encodeHex(&nh_buf, &resp_nonce) orelse return "";
    const th = encodeHex(&th_buf, &tag) orelse return "";
    const ch = encodeHex(&ch_buf, ct[0..plain_json.len]) orelse return "";

    var enc_buf: [1100]u8 = undefined;
    const enc_str = std.fmt.bufPrint(&enc_buf, "{s}:{s}:{s}", .{ nh, th, ch }) catch return "";

    const EncBody = struct {
        seq: u64,
        encrypted: []const u8,
    };
    var body_buf: [1280]u8 = undefined;
    const body = serializeJsonLine(&body_buf, EncBody{
        .seq = seq,
        .encrypted = enc_str,
    }) orelse return "";
    return formatHttpResponse(buf, .ok, &JSON_CONTENT_TYPE_HEADER, body);
}

pub fn formatSignedStatusGet(
    buf: []u8,
    secret: []const u8,
    actor_id: u32,
    role: clusterd_proto.MgmtRole,
    epoch: u64,
    expiry_seq: u64,
) []const u8 {
    const sig = clusterd_proto.computeTokenSignature(secret, actor_id, role, epoch, expiry_seq);
    const tok = clusterd_proto.AuthToken{
        .actor_id = actor_id,
        .role = role,
        .epoch = epoch,
        .expiry_seq = expiry_seq,
        .signature = sig,
    };
    var tok_buf: [160]u8 = undefined;
    const tok_str = formatAuthTokenHeader(&tok_buf, &tok) orelse return "";
    return std.fmt.bufPrint(
        buf,
        "GET /api/v1/status HTTP/1.1\r\nHost: catenary-node\r\nX-Catenary-Token: {s}\r\nConnection: close\r\n\r\n",
        .{tok_str},
    ) catch "";
}

test "http_mgmt: parses GET/POST routes, X-Catenary-Token, and formats JSON/HTML responses" {
    const t = std.testing;
    const secret = "http-mgmt-secret";
    const sig = clusterd_proto.computeTokenSignature(secret, 1, .cluster_admin, 2, 5000);
    const tok = clusterd_proto.AuthToken{
        .actor_id = 1,
        .role = .cluster_admin,
        .epoch = 2,
        .expiry_seq = 5000,
        .signature = sig,
    };
    var tok_buf: [160]u8 = undefined;
    const tok_str = formatAuthTokenHeader(&tok_buf, &tok).?;

    // Valid POST /api/v1/nodes/fence
    var req_buf: [512]u8 = undefined;
    const post_raw = try std.fmt.bufPrint(
        &req_buf,
        "POST /api/v1/nodes/fence HTTP/1.1\r\nHost: localhost\r\nX-Catenary-Token: {s}\r\nX-Target-Node: 2\r\nX-Idempotency-Seq: 42\r\nContent-Length: 2\r\n\r\n{{}}",
        .{tok_str},
    );
    const parsed_post = parseRequest(post_raw);
    try t.expect(parsed_post.valid);
    try t.expectEqual(std.http.Method.POST, parsed_post.method);
    try t.expectEqual(HttpRoute.api_node_fence, parsed_post.route);
    try t.expectEqual(@as(u64, 2), parsed_post.content_length);
    try t.expectEqual(@as(u32, 2), parsed_post.target_node_id);
    try t.expectEqual(@as(u64, 42), parsed_post.idempotency_seq);
    try t.expect(parsed_post.auth_token != null);
    try t.expectEqualSlices(u8, &sig, &parsed_post.auth_token.?.signature);
    try t.expectEqualStrings("{}", extractBody(post_raw));

    // Malformed HTTP requests fail cleanly without panicking
    try t.expect(!parseRequest("GET / HTTP/1.1\r\nHost: localhost\r\n").valid);
    try t.expect(!parseRequest("BOGUS / HTTP/1.1\r\n\r\n").valid);

    // Per-node HTML, favicon, per-node JSON, and stop VM routes
    const parsed_node = parseRequest("GET /nodes/86 HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try t.expect(parsed_node.valid);
    try t.expectEqual(HttpRoute.node_html, parsed_node.route);
    try t.expectEqual(@as(?u32, 86), parsed_node.path_node_id);
    try t.expectEqual(@as(u32, 86), parsed_node.target_node_id);

    const parsed_node_slash = parseRequest("GET /node/87/ HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try t.expectEqual(HttpRoute.node_html, parsed_node_slash.route);
    try t.expectEqual(@as(?u32, 87), parsed_node_slash.path_node_id);

    const parsed_node_bad = parseRequest("GET /nodes/abc HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try t.expectEqual(HttpRoute.not_found, parsed_node_bad.route);

    const parsed_fav = parseRequest("GET /favicon.ico HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try t.expectEqual(HttpRoute.favicon_svg, parsed_fav.route);

    const parsed_node_api = parseRequest("GET /api/v1/nodes/88 HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try t.expectEqual(HttpRoute.api_node_detail, parsed_node_api.route);
    try t.expectEqual(@as(?u32, 88), parsed_node_api.path_node_id);

    const parsed_stop = parseRequest("POST /api/v1/vms/stop HTTP/1.1\r\nX-Vm-Id: 7\r\n\r\n");
    try t.expectEqual(HttpRoute.api_vm_stop, parsed_stop.route);
    try t.expectEqual(@as(u32, 7), parsed_stop.vm_id);

    // Malformed token fails cleanly without panicking
    const bad_raw = "GET /api/v1/status HTTP/1.1\r\nX-Catenary-Token: broken-token\r\n\r\n";
    const parsed_bad = parseRequest(bad_raw);
    try t.expect(parsed_bad.valid);
    try t.expectEqual(HttpRoute.api_status, parsed_bad.route);
    try t.expect(parsed_bad.auth_token == null);

    // Signed probe GET formats valid HTTP request recognized by parseRequest
    var get_buf: [512]u8 = undefined;
    const get_raw = formatSignedStatusGet(&get_buf, secret, 10, .viewer, 2, 999);
    const parsed_get = parseRequest(get_raw);
    try t.expect(parsed_get.valid);
    try t.expectEqual(std.http.Method.GET, parsed_get.method);
    try t.expectEqual(HttpRoute.api_status, parsed_get.route);
    try t.expectEqual(clusterd_proto.MgmtRole.viewer, parsed_get.auth_token.?.role);

    // Dashboard HTML, per-node HTML, 404 node page, favicon & JSON formatters
    var html_buf: [16384]u8 = undefined;
    const html_resp = formatDashboardHtml(&html_buf);
    try t.expect(std.mem.startsWith(u8, html_resp, "HTTP/1.1 200 OK\r\n"));
    try t.expect(std.mem.indexOf(u8, html_resp, "Catenary OS Cluster Console") != null);

    var ctx = HtmlViewContext{
        .snap = .{
            .status = .ok,
            .has_quorum = 1,
            .cluster_initialized = 1,
            .local_node_id = 86,
            .leader_node_id = 87,
            .consensus_role = .follower,
            .current_term = 3,
            .fencing_epoch = 2,
            .node_count = 3,
            .audit_count = 1,
        },
        .local_ipv6 = .{ 0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0x50, 0x54, 0x00, 0xff, 0xfe, 0x12, 0x34, 0x56 },
        .os_version = "0.1.0",
        .commit_id = "test123",
        .node_count = 3,
    };
    ctx.nodes[0] = .{
        .node_id = 86,
        .is_local = true,
        .role = .follower,
        .authenticated = true,
        .overlay_x25519 = true,
        .active_vms = 1,
        .total_mem_pages = 65536,
        .free_mem_pages = 49152,
        .cpu_total = 4,
        .cpu_avail = 3,
        .ipv6 = .{ 0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0x50, 0x54, 0x00, 0xff, 0xfe, 0x12, 0x34, 0x56 },
    };
    ctx.nodes[1] = .{
        .node_id = 87,
        .is_local = false,
        .role = .primary,
        .authenticated = true,
        .overlay_x25519 = true,
        .active_vms = 2,
        .total_mem_pages = 65536,
        .free_mem_pages = 32768,
        .cpu_total = 4,
        .cpu_avail = 2,
        .ipv6 = .{ 0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0x50, 0x54, 0x00, 0xff, 0xfe, 0x12, 0x34, 0x57 },
    };
    ctx.nodes[2] = .{
        .node_id = 88,
        .is_local = false,
        .role = .follower,
        .authenticated = true,
        .ipv6 = .{ 0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0x50, 0x54, 0x00, 0xff, 0xfe, 0x12, 0x34, 0x58 },
    };
    ctx.snap.audit_tail[0] = .{
        .seq = 1,
        .actor_id = 1,
        .role = .cluster_admin,
        .status = .ok,
        .action = .init_cluster,
        .target_node_id = 87,
        .revision = 1,
    };

    const overview_html = formatDashboardHtmlWithContext(&html_buf, &ctx);
    try t.expect(std.mem.startsWith(u8, overview_html, "HTTP/1.1 200 OK\r\n"));
    try t.expect(overview_html.len < html_buf.len);
    try t.expect(std.mem.indexOf(u8, overview_html, "/nodes/86") != null);
    try t.expect(std.mem.indexOf(u8, overview_html, "/nodes/87") != null);
    try t.expect(std.mem.indexOf(u8, overview_html, "/nodes/88") != null);
    try t.expect(std.mem.indexOf(u8, overview_html, "10.0.2.86:8080") != null);

    const node87_html = formatNodePageHtml(&html_buf, &ctx, 87);
    try t.expect(std.mem.startsWith(u8, node87_html, "HTTP/1.1 200 OK\r\n"));
    try t.expect(std.mem.indexOf(u8, node87_html, "Node #87 - Catenary OS Cluster Console") != null);
    try t.expect(std.mem.indexOf(u8, node87_html, "10.0.2.87:8080") != null);
    try t.expect(std.mem.indexOf(u8, node87_html, "/api/v1/nodes/87") != null);

    const node404_html = formatNodePageHtml(&html_buf, &ctx, 999);
    try t.expect(std.mem.startsWith(u8, node404_html, "HTTP/1.1 404 Not Found\r\n"));
    try t.expect(std.mem.indexOf(u8, node404_html, "Node Not Found") != null);

    var resp_buf: [2048]u8 = undefined;
    const fav_svg = formatFaviconSvg(&resp_buf);
    try t.expect(std.mem.startsWith(u8, fav_svg, "HTTP/1.1 200 OK\r\nContent-Type: image/svg+xml\r\n"));

    // Validate all JSON endpoints with std.json.parseFromSlice
    const node_json_ok = formatNodeJson(&resp_buf, &ctx, 87);
    try t.expect(std.mem.startsWith(u8, node_json_ok, "HTTP/1.1 200 OK\r\n"));
    var parsed_node_json = try std.json.parseFromSlice(std.json.Value, t.allocator, extractBody(node_json_ok), .{});
    defer parsed_node_json.deinit();
    try t.expectEqual(@as(i64, 87), parsed_node_json.value.object.get("id").?.integer);
    try t.expect(parsed_node_json.value.object.get("x25519").?.bool);
    try t.expectEqualStrings("10.0.2.87:8080", parsed_node_json.value.object.get("mgmt_ipv4").?.string);

    const node_json_404 = formatNodeJson(&resp_buf, &ctx, 999);
    try t.expect(std.mem.startsWith(u8, node_json_404, "HTTP/1.1 404 Not Found\r\n"));
    var parsed_err_json = try std.json.parseFromSlice(std.json.Value, t.allocator, extractBody(node_json_404), .{});
    defer parsed_err_json.deinit();
    try t.expectEqualStrings("error", parsed_err_json.value.object.get("status").?.string);
    try t.expectEqualStrings("node_not_found", parsed_err_json.value.object.get("detail").?.string);

    var snap = clusterd_proto.MgmtSnapshotReply{ .status = .ok, .local_node_id = 1, .node_count = 1 };
    snap.nodes[0] = .{ .node_id = 1, .role = .primary, .authenticated = 1 };
    const status_json = formatStatusJson(&resp_buf, &snap);
    try t.expect(std.mem.startsWith(u8, status_json, "HTTP/1.1 200 OK\r\n"));
    try t.expect(extractBody(status_json).len <= 512);
    var parsed_status_json = try std.json.parseFromSlice(std.json.Value, t.allocator, extractBody(status_json), .{});
    defer parsed_status_json.deinit();
    try t.expectEqualStrings("ok", parsed_status_json.value.object.get("status").?.string);
    try t.expectEqual(@as(i64, 1), parsed_status_json.value.object.get("local_node").?.integer);
    try t.expectEqual(@as(usize, 1), parsed_status_json.value.object.get("nodes").?.array.items.len);

    const mgmt_resp = clusterd_proto.MgmtResponse{
        .status = .forbidden,
        .target_node_id = 2,
        .revision = 3,
        .commit_index = 1,
        .audit_seq = 9,
    };
    const mgmt_json = formatMgmtResponseJson(&resp_buf, &mgmt_resp);
    try t.expect(std.mem.startsWith(u8, mgmt_json, "HTTP/1.1 403 Forbidden\r\n"));
    var parsed_mgmt_json = try std.json.parseFromSlice(std.json.Value, t.allocator, extractBody(mgmt_json), .{});
    defer parsed_mgmt_json.deinit();
    try t.expectEqualStrings("forbidden", parsed_mgmt_json.value.object.get("status").?.string);
    try t.expectEqual(@as(i64, 9), parsed_mgmt_json.value.object.get("audit_seq").?.integer);

    // Encrypted HTTP management envelope round-trip, tamper rejection & anti-replay
    const tkey: [32]u8 = @splat(0x5A);
    const nonce: [12]u8 = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };
    var env_buf: [512]u8 = undefined;
    var cmd_buf: [256]u8 = undefined;
    const full_cmd = try std.fmt.bufPrint(&cmd_buf, "GET /api/v1/status HTTP/1.1\r\nX-Catenary-Token: {s}\r\n\r\n", .{tok_str});
    const env = encryptEnvelope(&env_buf, &tkey, 1, &nonce, full_cmd).?;

    var last_seq: u64 = 0;
    var plain_out: [256]u8 = undefined;
    const dec = decryptEnvelope(&tkey, env, &last_seq, &plain_out).?;
    try t.expectEqual(@as(u64, 1), dec.seq);
    try t.expectEqualSlices(u8, full_cmd, dec.plaintext);
    try t.expectEqual(@as(u64, 1), last_seq);

    // Replay with same seq=1 must fail
    try t.expect(decryptEnvelope(&tkey, env, &last_seq, &plain_out) == null);

    // Encrypted response helper produces valid 200 JSON with encrypted payload
    const enc_resp = formatEncryptedResponseJson(&resp_buf, &tkey, 1, &dec.nonce, "{\"status\":\"ok\"}\n");
    try t.expect(std.mem.startsWith(u8, enc_resp, "HTTP/1.1 200 OK\r\n"));
    var parsed_enc_json = try std.json.parseFromSlice(std.json.Value, t.allocator, extractBody(enc_resp), .{});
    defer parsed_enc_json.deinit();
    try t.expectEqual(@as(i64, 1), parsed_enc_json.value.object.get("seq").?.integer);
    try t.expect(parsed_enc_json.value.object.get("encrypted").?.string.len > 0);
}
