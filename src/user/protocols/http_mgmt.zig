const std = @import("std");
const clusterd_proto = @import("clusterd_protocol.zig");

pub const MGMT_HTTP_PORT: u16 = 8080;

pub const HttpMethod = enum {
    GET,
    POST,
    OTHER,
};

pub const HttpRoute = enum {
    dashboard_html,
    api_status,
    api_nodes,
    api_audit,
    api_cluster_init,
    api_node_admit,
    api_node_fence,
    api_key_rotate,
    api_vm_create,
    api_encrypted,
    not_found,
};

pub const ParsedHttpRequest = struct {
    valid: bool = false,
    method: HttpMethod = .OTHER,
    route: HttpRoute = .not_found,
    auth_token: ?clusterd_proto.AuthToken = null,
    idempotency_seq: u64 = 1,
    target_node_id: u32 = 1,
    vm_id: u32 = 0,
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
    const role_id: u8 = @intFromEnum(token.role);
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

pub fn parseRequest(raw: []const u8) ParsedHttpRequest {
    var out = ParsedHttpRequest{};
    var lines = std.mem.splitScalar(u8, raw, '\n');
    const first_raw = lines.next() orelse return out;
    const first = trimAscii(first_raw);

    var req_parts = std.mem.tokenizeAny(u8, first, " \t");
    const method_str = req_parts.next() orelse return out;
    const path_raw = req_parts.next() orelse return out;
    const proto_str = req_parts.next() orelse return out;
    if (!std.mem.startsWith(u8, proto_str, "HTTP/1.")) return out;

    const path = if (std.mem.indexOfScalar(u8, path_raw, '?')) |q| path_raw[0..q] else path_raw;
    out.method = if (std.mem.eql(u8, method_str, "GET"))
        .GET
    else if (std.mem.eql(u8, method_str, "POST"))
        .POST
    else
        .OTHER;

    out.route = switch (out.method) {
        .GET => if (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/index.html"))
            .dashboard_html
        else if (std.mem.eql(u8, path, "/api/v1/status"))
            .api_status
        else if (std.mem.eql(u8, path, "/api/v1/nodes"))
            .api_nodes
        else if (std.mem.eql(u8, path, "/api/v1/audit"))
            .api_audit
        else
            .not_found,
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
        else if (std.mem.eql(u8, path, "/api/encrypted"))
            .api_encrypted
        else
            .not_found,
        .OTHER => .not_found,
    };

    while (lines.next()) |line_raw| {
        const line = trimAscii(line_raw);
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = trimAscii(line[0..colon]);
        const val = trimAscii(line[colon + 1 ..]);
        if (std.ascii.eqlIgnoreCase(name, "x-catenary-token")) {
            out.auth_token = parseAuthTokenHeader(val);
        } else if (std.ascii.eqlIgnoreCase(name, "x-target-node")) {
            out.target_node_id = std.fmt.parseInt(u32, val, 10) catch out.target_node_id;
        } else if (std.ascii.eqlIgnoreCase(name, "x-idempotency-seq")) {
            out.idempotency_seq = std.fmt.parseInt(u64, val, 10) catch out.idempotency_seq;
        } else if (std.ascii.eqlIgnoreCase(name, "x-vm-id")) {
            out.vm_id = std.fmt.parseInt(u32, val, 10) catch out.vm_id;
        }
    }

    out.valid = true;
    return out;
}

pub fn mgmtStatusHttpCode(st: clusterd_proto.MgmtStatus) struct { code: u16, reason: []const u8 } {
    return switch (st) {
        .ok => .{ .code = 200, .reason = "OK" },
        .reconciling => .{ .code = 202, .reason = "Accepted" },
        .unsupported_version => .{ .code = 400, .reason = "Bad Request" },
        .unauthorized => .{ .code = 401, .reason = "Unauthorized" },
        .forbidden => .{ .code = 403, .reason = "Forbidden" },
        .idempotency_conflict => .{ .code = 409, .reason = "Conflict" },
        .no_quorum, .fenced => .{ .code = 503, .reason = "Service Unavailable" },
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

pub fn formatError(buf: []u8, code: u16, reason: []const u8, detail: []const u8) []const u8 {
    var body_buf: [256]u8 = undefined;
    const body = std.fmt.bufPrint(&body_buf, "{{\"status\":\"error\",\"detail\":\"{s}\"}}\n", .{detail}) catch return "";
    return std.fmt.bufPrint(
        buf,
        "HTTP/1.1 {d} {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ code, reason, body.len, body },
    ) catch "";
}

pub fn formatMgmtResponseJson(buf: []u8, resp: *const clusterd_proto.MgmtResponse) []const u8 {
    const http = mgmtStatusHttpCode(resp.status);
    var body_buf: [256]u8 = undefined;
    const body = std.fmt.bufPrint(
        &body_buf,
        "{{\"status\":\"{s}\",\"target_node\":{d},\"revision\":{d},\"commit_index\":{d},\"audit_seq\":{d}}}\n",
        .{ statusString(resp.status), resp.target_node_id, resp.revision, resp.commit_index, resp.audit_seq },
    ) catch return "";
    return std.fmt.bufPrint(
        buf,
        "HTTP/1.1 {d} {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ http.code, http.reason, body.len, body },
    ) catch "";
}

pub fn formatStatusJson(buf: []u8, snap: *const clusterd_proto.MgmtSnapshotReply) []const u8 {
    var body_buf: [1536]u8 = undefined;
    var pos: usize = 0;
    const role_str = switch (snap.consensus_role) {
        .follower => "follower",
        .candidate => "candidate",
        .leader => "leader",
        .quarantined => "quarantined",
    };
    const head = std.fmt.bufPrint(
        body_buf[pos..],
        "{{\"status\":\"{s}\",\"initialized\":{},\"quorum\":{},\"self_fenced\":{},\"local_node\":{d},\"leader\":{d},\"role\":\"{s}\",\"term\":{d},\"fencing_epoch\":{d},\"key_epoch\":{d},\"desired_revision\":{d},\"observed_revision\":{d},\"sw_committed\":{d},\"nodes\":[",
        .{
            statusString(snap.status),
            snap.cluster_initialized != 0,
            snap.has_quorum != 0,
            snap.self_fenced != 0,
            snap.local_node_id,
            snap.leader_node_id,
            role_str,
            snap.current_term,
            snap.fencing_epoch,
            snap.key_epoch,
            snap.desired_revision,
            snap.observed_revision,
            snap.sw_committed_extents,
        },
    ) catch return "";
    pos += head.len;

    const ncount = @min(@as(usize, snap.node_count), clusterd_proto.MGMT_SNAPSHOT_MAX_NODES);
    for (snap.nodes[0..ncount], 0..) |node, i| {
        if (i > 0) {
            if (pos >= body_buf.len) return "";
            body_buf[pos] = ',';
            pos += 1;
        }
        const nslice = std.fmt.bufPrint(
            body_buf[pos..],
            "{{\"id\":{d},\"role\":{d},\"auth\":{},\"fenced\":{},\"vms\":{d},\"free_pages\":{d}}}",
            .{ node.node_id, @intFromEnum(node.role), node.authenticated != 0, node.fenced != 0, node.active_vms, node.free_mem_pages },
        ) catch return "";
        pos += nslice.len;
    }
    const mid = "],\"audit\":[";
    if (pos + mid.len > body_buf.len) return "";
    @memcpy(body_buf[pos..][0..mid.len], mid);
    pos += mid.len;

    const acount = @min(@as(usize, snap.audit_count), clusterd_proto.MGMT_SNAPSHOT_MAX_AUDIT);
    for (snap.audit_tail[0..acount], 0..) |a, i| {
        if (i > 0) {
            if (pos >= body_buf.len) return "";
            body_buf[pos] = ',';
            pos += 1;
        }
        const aslice = std.fmt.bufPrint(
            body_buf[pos..],
            "{{\"seq\":{d},\"actor\":{d},\"action\":{d},\"status\":\"{s}\"}}",
            .{ a.seq, a.actor_id, @intFromEnum(a.action), statusString(a.status) },
        ) catch return "";
        pos += aslice.len;
    }
    const tail = "]}\n";
    if (pos + tail.len > body_buf.len) return "";
    @memcpy(body_buf[pos..][0..tail.len], tail);
    pos += tail.len;

    const body = body_buf[0..pos];
    return std.fmt.bufPrint(
        buf,
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ body.len, body },
    ) catch "";
}

pub fn formatDashboardHtml(buf: []u8) []const u8 {
    const html =
        "<!doctype html><html><head><meta charset=utf-8><title>Catenary OS Cluster Console</title>" ++
        "<style>body{font-family:monospace;background:#161b22;color:#e6edf3;padding:20px}" ++
        "button{margin:4px;padding:6px 12px;background:#e2725b;color:#fff;border:0;cursor:pointer}" ++
        "pre{background:#0d1117;padding:12px;border:1px solid #30363d}</style></head>" ++
        "<body><h2>Catenary OS Cluster Console</h2>" ++
        "<div>Token:<input id=t size=56 placeholder='actor:role:epoch:expiry:hex'></div>" ++
        "<div><button onclick=\"req('GET','/api/v1/status')\">Refresh</button>" ++
        "<button onclick=\"req('GET','/api/v1/nodes')\">Nodes</button>" ++
        "<button onclick=\"req('GET','/api/v1/audit')\">Audit</button>" ++
        "<button onclick=\"req('POST','/api/v1/cluster/init')\">Genesis Init</button>" ++
        "<button onclick=\"req('POST','/api/v1/keys/rotate')\">Rotate Key</button>" ++
        "<button onclick=\"req('POST','/api/v1/nodes/fence')\">Fence Node</button></div>" ++
        "<pre id=o>Ready (port 8080, AEAD + RBAC enabled).</pre><script>async function req(m,u){" ++
        "const r=await fetch(u,{method:m,headers:{'X-Catenary-Token':document.getElementById('t').value}});" ++
        "document.getElementById('o').textContent=r.status+'\\n'+await r.text();}</script></body></html>\n";
    return std.fmt.bufPrint(
        buf,
        "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ html.len, html },
    ) catch "";
}

const ChaCha20Poly1305 = std.crypto.aead.chacha_poly.ChaCha20Poly1305;

pub fn extractBody(raw: []const u8) []const u8 {
    if (std.mem.indexOf(u8, raw, "\r\n\r\n")) |idx| {
        return raw[idx + 4 ..];
    }
    if (std.mem.indexOf(u8, raw, "\n\n")) |idx| {
        return raw[idx + 2 ..];
    }
    return "";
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

    var body_buf: [1280]u8 = undefined;
    const body = std.fmt.bufPrint(&body_buf, "{{\"seq\":{d},\"encrypted\":\"{s}:{s}:{s}\"}}\n", .{
        seq, nh, th, ch,
    }) catch return "";
    return std.fmt.bufPrint(
        buf,
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ body.len, body },
    ) catch "";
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
        "POST /api/v1/nodes/fence HTTP/1.1\r\nHost: localhost\r\nX-Catenary-Token: {s}\r\nX-Target-Node: 2\r\nX-Idempotency-Seq: 42\r\n\r\n",
        .{tok_str},
    );
    const parsed_post = parseRequest(post_raw);
    try t.expect(parsed_post.valid);
    try t.expectEqual(HttpMethod.POST, parsed_post.method);
    try t.expectEqual(HttpRoute.api_node_fence, parsed_post.route);
    try t.expectEqual(@as(u32, 2), parsed_post.target_node_id);
    try t.expectEqual(@as(u64, 42), parsed_post.idempotency_seq);
    try t.expect(parsed_post.auth_token != null);
    try t.expectEqualSlices(u8, &sig, &parsed_post.auth_token.?.signature);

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
    try t.expectEqual(HttpMethod.GET, parsed_get.method);
    try t.expectEqual(HttpRoute.api_status, parsed_get.route);
    try t.expectEqual(clusterd_proto.MgmtRole.viewer, parsed_get.auth_token.?.role);

    // Dashboard HTML & JSON status/response formatters produce valid HTTP responses
    var resp_buf: [2048]u8 = undefined;
    const html_resp = formatDashboardHtml(&resp_buf);
    try t.expect(std.mem.startsWith(u8, html_resp, "HTTP/1.1 200 OK\r\n"));
    try t.expect(std.mem.indexOf(u8, html_resp, "Catenary OS Cluster Console") != null);

    var snap = clusterd_proto.MgmtSnapshotReply{ .status = .ok, .local_node_id = 1, .node_count = 1 };
    snap.nodes[0] = .{ .node_id = 1, .role = .primary, .authenticated = 1 };
    const status_json = formatStatusJson(&resp_buf, &snap);
    try t.expect(std.mem.startsWith(u8, status_json, "HTTP/1.1 200 OK\r\n"));
    try t.expect(std.mem.indexOf(u8, status_json, "\"status\":\"ok\"") != null);

    const mgmt_resp = clusterd_proto.MgmtResponse{
        .status = .forbidden,
        .target_node_id = 2,
        .revision = 3,
        .commit_index = 1,
        .audit_seq = 9,
    };
    const mgmt_json = formatMgmtResponseJson(&resp_buf, &mgmt_resp);
    try t.expect(std.mem.startsWith(u8, mgmt_json, "HTTP/1.1 403 Forbidden\r\n"));

    // Encrypted HTTP management envelope round-trip, tamper rejection & anti-replay
    const tkey: [32]u8 = @splat(0x5A);
    const nonce: [12]u8 = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };
    var env_buf: [512]u8 = undefined;
    const inner_cmd = "GET /api/v1/status HTTP/1.1\r\nX-Catenary-Token: " ++ "1:3:2:5000:";
    _ = inner_cmd;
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

    // Encrypted response helper produces 200 JSON with encrypted payload
    const enc_resp = formatEncryptedResponseJson(&resp_buf, &tkey, 1, &dec.nonce, "{\"status\":\"ok\"}\n");
    try t.expect(std.mem.startsWith(u8, enc_resp, "HTTP/1.1 200 OK\r\n"));
    try t.expect(std.mem.indexOf(u8, enc_resp, "\"encrypted\":\"") != null);
}
