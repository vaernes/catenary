const std = @import("std");

pub const MAX_PORTS: usize = 32;
pub const MAX_RULES_PER_DIRECTION: usize = 16;
pub const MAX_FRAME_SIZE: usize = 1514;
pub const MAX_DELIVERIES: usize = MAX_PORTS;
const ZERO_MAC: [6]u8 = @splat(0);
const BROADCAST_MAC: [6]u8 = @splat(0xFF);

pub const SegmentId = u64;
pub const PortId = u32;
pub const AttachmentGeneration = u64;

pub const IpVersion = enum(u8) {
    ipv4 = 4,
    ipv6 = 6,
};

pub const Rule = struct {
    ip_version: IpVersion,
    protocol: u8,
    destination: [16]u8,
    destination_port_first: u16,
    destination_port_last: u16,
};

pub const Policy = struct {
    ingress: [MAX_RULES_PER_DIRECTION]Rule = undefined,
    ingress_count: u8 = 0,
    egress: [MAX_RULES_PER_DIRECTION]Rule = undefined,
    egress_count: u8 = 0,
};

pub const AddressBindings = struct {
    ipv4_addresses: [4][4]u8 = @splat(@splat(0)),
    ipv4_count: u8 = 0,
    ipv6_addresses: [4][16]u8 = @splat(@splat(0)),
    ipv6_count: u8 = 0,
};

pub const BindingError = error{ InvalidBindings, AddressConflict, Stale, RevisionExhausted };

pub const PortConfig = struct {
    id: PortId,
    segment: SegmentId,
    mac: [6]u8,
    ipv4_addresses: [4][4]u8 = @splat(@splat(0)),
    ipv4_count: u8 = 0,
    ipv6_addresses: [4][16]u8 = @splat(@splat(0)),
    ipv6_count: u8 = 0,
    policy: Policy = .{},
};

pub const Delivery = struct {
    port_id: PortId,
    generation: AttachmentGeneration,
};

pub const DropReason = enum {
    none,
    unknown_source,
    stale_generation,
    malformed_frame,
    spoofed_mac,
    unauthorized_source_address,
    unsupported_packet,
    egress_denied,
    no_eligible_destination,
    arp_spoof,
    neighbor_spoof,
    router_message_denied,
};

pub const DROP_REASON_COUNT: usize = std.enums.values(DropReason).len;

/// Bounded per-switch observability counters. `drops[@intFromEnum(reason)]`
/// counts frames rejected for that reason; `bootstrap_forwarded` counts
/// validated ARP/NDP frames; `forwarded` counts policy-approved data frames.
pub const Counters = struct {
    forwarded: u64 = 0,
    bootstrap_forwarded: u64 = 0,
    drops: [DROP_REASON_COUNT]u64 = @splat(0),
};

pub const Direction = enum(u8) { ingress = 0, egress = 1 };

pub const RuleError = error{ Stale, Invalid, Duplicate, Full, RevisionExhausted };

pub const Decision = struct {
    deliveries: [MAX_DELIVERIES]Delivery = undefined,
    count: usize = 0,
    drop_reason: DropReason = .none,
};

pub const OverlayEgressAllow = struct {
    segment: SegmentId,
    policy_revision: u64,
    is_bootstrap: bool,
    ip_version: u8,
    protocol: u8,
    src_ip: [16]u8,
    dst_ip: [16]u8,
    src_port: u16,
    dst_port: u16,
};

pub const OverlayEgressDecision = union(enum) {
    allow: OverlayEgressAllow,
    deny: DropReason,
};

const Port = struct {
    active: bool = false,
    generation: AttachmentGeneration = 0,
    policy_revision: u64 = 0,
    initial_bindings: AddressBindings = .{},
    config: PortConfig = undefined,
};

const FrameKind = enum { transport, arp_request, arp_reply, ndp_solicit, ndp_advert, router_discovery };

const ParsedFrame = struct {
    destination_mac: [6]u8,
    ip_version: IpVersion,
    source_ip: [16]u8,
    destination_ip: [16]u8,
    protocol: u8,
    source_port: u16 = 0,
    destination_port: u16,
    kind: FrameKind = .transport,
    /// ARP target protocol address or NDP target address (IPv4 uses the first 4 bytes).
    target_ip: [16]u8 = @splat(0),
    /// ARP target hardware address.
    target_mac: [6]u8 = @splat(0),
    /// ARP sender hardware address.
    sender_mac: [6]u8 = @splat(0),
    /// NDP link-layer address option (source LLA for NS, target LLA for NA), if present.
    nd_option_mac: ?[6]u8 = null,
};

pub const Switch = struct {
    ports: [MAX_PORTS]Port = @splat(.{}),
    next_generation: AttachmentGeneration = 0,
    counters: Counters = .{},

    /// Like `decide`, but also records the outcome in `counters`.
    pub fn decideCounted(
        self: *Switch,
        source_id: PortId,
        source_generation: AttachmentGeneration,
        frame: []const u8,
    ) Decision {
        const decision = self.decide(source_id, source_generation, frame);
        if (decision.count == 0) {
            self.counters.drops[@intFromEnum(decision.drop_reason)] +|= 1;
        } else if (isBootstrapFrame(frame)) {
            self.counters.bootstrap_forwarded +|= 1;
        } else {
            self.counters.forwarded +|= 1;
        }
        return decision;
    }

    pub fn addRule(
        self: *Switch,
        id: PortId,
        generation: AttachmentGeneration,
        expected_revision: u64,
        direction: Direction,
        rule: Rule,
    ) RuleError!u64 {
        if (!validRule(rule)) return error.Invalid;
        const port = self.findPort(id) orelse return error.Stale;
        if (port.generation != generation or port.policy_revision != expected_revision) return error.Stale;
        const next_revision = std.math.add(u64, port.policy_revision, 1) catch return error.RevisionExhausted;
        const policy = &port.config.policy;
        const rules: []Rule = if (direction == .ingress) policy.ingress[0..] else policy.egress[0..];
        const count: *u8 = if (direction == .ingress) &policy.ingress_count else &policy.egress_count;
        for (rules[0..count.*]) |existing| {
            if (sameRule(existing, rule)) return error.Duplicate;
        }
        if (count.* >= MAX_RULES_PER_DIRECTION) return error.Full;
        rules[count.*] = rule;
        count.* += 1;
        port.policy_revision = next_revision;
        return next_revision;
    }

    pub fn clearRules(
        self: *Switch,
        id: PortId,
        generation: AttachmentGeneration,
        expected_revision: u64,
    ) RuleError!u64 {
        const port = self.findPort(id) orelse return error.Stale;
        if (port.generation != generation or port.policy_revision != expected_revision) return error.Stale;
        const next_revision = std.math.add(u64, port.policy_revision, 1) catch return error.RevisionExhausted;
        port.config.policy = .{};
        port.policy_revision = next_revision;
        return next_revision;
    }

    pub fn attach(self: *Switch, config: PortConfig) ?AttachmentGeneration {
        if (config.id == 0 or config.segment == 0) return null;
        if (!isUnicastMac(&config.mac) or config.ipv4_count > config.ipv4_addresses.len or
            config.ipv6_count > config.ipv6_addresses.len or
            config.policy.ingress_count > MAX_RULES_PER_DIRECTION or
            config.policy.egress_count > MAX_RULES_PER_DIRECTION or
            !validAddresses(&config) or !validPolicy(config.policy))
        {
            return null;
        }

        var free_slot: ?usize = null;
        for (&self.ports, 0..) |*port, idx| {
            if (port.active) {
                if (port.config.id == config.id) {
                    if (sameAttachment(port, config)) return port.generation;
                    return null;
                }
                if (port.config.segment == config.segment and std.mem.eql(u8, &port.config.mac, &config.mac)) return null;
                if (port.config.segment == config.segment and addressBindingConflicts(&port.config, &config)) return null;
            } else if (free_slot == null) {
                free_slot = idx;
            }
        }

        const idx = free_slot orelse return null;
        const next_generation = std.math.add(AttachmentGeneration, self.next_generation, 1) catch return null;
        self.next_generation = next_generation;
        self.ports[idx] = .{
            .active = true,
            .generation = next_generation,
            .policy_revision = 1,
            .initial_bindings = bindingsForConfig(&config),
            .config = config,
        };
        return next_generation;
    }

    pub fn detach(self: *Switch, id: PortId, generation: AttachmentGeneration) bool {
        for (&self.ports) |*port| {
            if (port.generation == 0) continue;
            if (port.config.id != id) continue;
            if (!port.active) {
                return port.generation == generation;
            }
            if (port.generation != generation) return false;
            port.active = false;
            return true;
        }
        return false;
    }

    pub fn replacePolicy(
        self: *Switch,
        id: PortId,
        generation: AttachmentGeneration,
        expected_revision: u64,
        policy: Policy,
    ) ?u64 {
        if (policy.ingress_count > MAX_RULES_PER_DIRECTION or
            policy.egress_count > MAX_RULES_PER_DIRECTION or !validPolicy(policy))
        {
            return null;
        }
        const port = self.findPort(id) orelse return null;
        if (port.generation != generation or port.policy_revision != expected_revision) return null;
        const next_revision = std.math.add(u64, port.policy_revision, 1) catch return null;
        port.config.policy = policy;
        port.policy_revision = next_revision;
        return next_revision;
    }

    pub fn replaceBindings(
        self: *Switch,
        id: PortId,
        generation: AttachmentGeneration,
        expected_revision: u64,
        bindings: AddressBindings,
    ) BindingError!u64 {
        if (bindings.ipv4_count > bindings.ipv4_addresses.len or
            bindings.ipv6_count > bindings.ipv6_addresses.len)
        {
            return error.InvalidBindings;
        }
        const port = self.findPort(id) orelse return error.Stale;
        if (port.generation != generation) return error.Stale;

        var updated = port.config;
        updated.ipv4_addresses = bindings.ipv4_addresses;
        updated.ipv4_count = bindings.ipv4_count;
        updated.ipv6_addresses = bindings.ipv6_addresses;
        updated.ipv6_count = bindings.ipv6_count;
        if (!validAddresses(&updated)) return error.InvalidBindings;

        const next_revision = std.math.add(u64, expected_revision, 1) catch return error.RevisionExhausted;
        if (port.policy_revision != expected_revision) {
            const current_bindings = bindingsForConfig(&port.config);
            if (port.policy_revision == next_revision and sameBindings(&current_bindings, &bindings) and
                port.config.policy.ingress_count == 0 and port.config.policy.egress_count == 0)
            {
                return port.policy_revision;
            }
            return error.Stale;
        }
        for (&self.ports) |*candidate| {
            if (candidate.active and candidate.config.id != id and
                candidate.config.segment == updated.segment and addressBindingConflicts(&candidate.config, &updated))
            {
                return error.AddressConflict;
            }
        }

        updated.policy = .{};
        port.config = updated;
        port.policy_revision = next_revision;
        return next_revision;
    }

    pub fn policyRevision(self: *const Switch, id: PortId, generation: AttachmentGeneration) ?u64 {
        const port = self.findPortConst(id) orelse return null;
        if (port.generation != generation) return null;
        return port.policy_revision;
    }

    pub fn currentGeneration(self: *const Switch, id: PortId) ?AttachmentGeneration {
        const port = self.findPortConst(id) orelse return null;
        return port.generation;
    }

    /// Built-in RFC 2131 DHCPv4 responder for bound MicroVM ports.
    /// Intercepts UDP 68 -> 67 DISCOVER/REQUEST frames from a bound VM (anti-spoof checked)
    /// and writes a complete Ethernet+IPv4+UDP+DHCPv4 OFFER/ACK reply assigning the VM's
    /// host-configured IPv4 address, /24 mask, gateway, and DNS.
    pub fn tryBuildDhcpv4Reply(
        self: *const Switch,
        source_id: PortId,
        source_generation: AttachmentGeneration,
        frame: []const u8,
        out_frame: []u8,
    ) ?usize {
        const DHCP_LEN: usize = 276; // 240B BOOTP+cookie + 34B options + 2B pad
        const REPLY_LEN: usize = 14 + 20 + 8 + DHCP_LEN; // 318 bytes
        if (out_frame.len < REPLY_LEN) return null;
        if (frame.len < 14 + 20 + 8 + 240) return null;

        const port = self.findPortConst(source_id) orelse return null;
        if (port.generation != source_generation or port.config.ipv4_count == 0) return null;
        if (!std.mem.eql(u8, frame[6..12], &port.config.mac)) return null;
        if (std.mem.readInt(u16, frame[12..14], .big) != 0x0800) return null;

        const ip = frame[14..];
        const version = ip[0] >> 4;
        const ihl = @as(usize, ip[0] & 0x0F) * 4;
        if (version != 4 or ihl < 20 or ip.len < ihl + 8 + 240) return null;
        if (ip[9] != 17) return null; // UDP

        const udp = ip[ihl..];
        const src_port = std.mem.readInt(u16, udp[0..2], .big);
        const dst_port = std.mem.readInt(u16, udp[2..4], .big);
        if (src_port != 68 or dst_port != 67) return null;

        const dhcp = udp[8..];
        if (dhcp[0] != 1 or dhcp[1] != 1 or dhcp[2] != 6) return null; // BOOTREQUEST, Ethernet, 6B
        if (!std.mem.eql(u8, dhcp[28..34], &port.config.mac)) return null;
        if (dhcp[236] != 99 or dhcp[237] != 130 or dhcp[238] != 83 or dhcp[239] != 99) return null;

        // Parse DHCP option 53 (Message Type)
        var req_type: u8 = 0;
        var opt_i: usize = 240;
        while (opt_i < dhcp.len) {
            const code = dhcp[opt_i];
            if (code == 255) break; // End
            if (code == 0) {
                opt_i += 1;
                continue;
            }
            if (opt_i + 1 >= dhcp.len) break;
            const olen: usize = dhcp[opt_i + 1];
            if (opt_i + 2 + olen > dhcp.len) break;
            if (code == 53 and olen == 1) {
                req_type = dhcp[opt_i + 2];
                break;
            }
            opt_i += 2 + olen;
        }
        const reply_type: u8 = switch (req_type) {
            1 => 2, // DISCOVER -> OFFER
            3 => 5, // REQUEST -> ACK
            else => return null,
        };

        const yiaddr = port.config.ipv4_addresses[0];
        const server_ip = [4]u8{ yiaddr[0], yiaddr[1], yiaddr[2], if (yiaddr[3] == 1) 254 else 1 };
        const server_mac = [6]u8{ 0x02, 0xCA, 0xFE, 0x00, 0x00, 0x01 };
        const bcast_flag = (std.mem.readInt(u16, dhcp[10..12], .big) & 0x8000) != 0;

        @memset(out_frame[0..REPLY_LEN], 0);

        // Ethernet header
        if (bcast_flag) {
            @memset(out_frame[0..6], 0xFF);
        } else {
            @memcpy(out_frame[0..6], &port.config.mac);
        }
        @memcpy(out_frame[6..12], &server_mac);
        std.mem.writeInt(u16, out_frame[12..14], 0x0800, .big);

        // IPv4 header
        const out_ip = out_frame[14..34];
        out_ip[0] = 0x45;
        std.mem.writeInt(u16, out_ip[2..4], @intCast(20 + 8 + DHCP_LEN), .big);
        out_ip[8] = 64; // TTL
        out_ip[9] = 17; // UDP
        @memcpy(out_ip[12..16], &server_ip);
        if (bcast_flag) {
            @memset(out_ip[16..20], 0xFF);
        } else {
            @memcpy(out_ip[16..20], &yiaddr);
        }
        var csum: u32 = 0;
        var wi: usize = 0;
        while (wi < 20) : (wi += 2) {
            csum += (@as(u32, out_ip[wi]) << 8) | out_ip[wi + 1];
        }
        while ((csum >> 16) != 0) csum = (csum & 0xFFFF) + (csum >> 16);
        std.mem.writeInt(u16, out_ip[10..12], @truncate(~csum), .big);

        // UDP header (checksum 0 is valid for IPv4 UDP per RFC 768)
        const out_udp = out_frame[34..42];
        std.mem.writeInt(u16, out_udp[0..2], 67, .big);
        std.mem.writeInt(u16, out_udp[2..4], 68, .big);
        std.mem.writeInt(u16, out_udp[4..6], @intCast(8 + DHCP_LEN), .big);

        // DHCPv4 payload (276 bytes)
        const out_dhcp = out_frame[42 .. 42 + DHCP_LEN];
        out_dhcp[0] = 2; // BOOTREPLY
        out_dhcp[1] = 1; // Ethernet
        out_dhcp[2] = 6; // MAC len
        @memcpy(out_dhcp[4..8], dhcp[4..8]); // xid
        @memcpy(out_dhcp[10..12], dhcp[10..12]); // flags
        @memcpy(out_dhcp[16..20], &yiaddr); // yiaddr
        @memcpy(out_dhcp[20..24], &server_ip); // siaddr
        @memcpy(out_dhcp[28..34], &port.config.mac); // chaddr
        out_dhcp[236] = 99;
        out_dhcp[237] = 130;
        out_dhcp[238] = 83;
        out_dhcp[239] = 99;

        // Options (32 bytes starting at 240)
        var o: usize = 240;
        out_dhcp[o] = 53;
        out_dhcp[o + 1] = 1;
        out_dhcp[o + 2] = reply_type;
        o += 3;
        out_dhcp[o] = 54;
        out_dhcp[o + 1] = 4;
        @memcpy(out_dhcp[o + 2 .. o + 6], &server_ip);
        o += 6;
        out_dhcp[o] = 51;
        out_dhcp[o + 1] = 4;
        std.mem.writeInt(u32, out_dhcp[o + 2 .. o + 6][0..4], 3600, .big);
        o += 6;
        out_dhcp[o] = 1;
        out_dhcp[o + 1] = 4;
        out_dhcp[o + 2] = 255;
        out_dhcp[o + 3] = 255;
        out_dhcp[o + 4] = 255;
        out_dhcp[o + 5] = 0;
        o += 6;
        out_dhcp[o] = 3;
        out_dhcp[o + 1] = 4;
        @memcpy(out_dhcp[o + 2 .. o + 6], &server_ip);
        o += 6;
        out_dhcp[o] = 6;
        out_dhcp[o + 1] = 4;
        @memcpy(out_dhcp[o + 2 .. o + 6], &server_ip);
        o += 6;
        out_dhcp[o] = 255; // End
        return REPLY_LEN;
    }

    /// Built-in RFC 4861 IPv6 SLAAC Router Advertisement responder.
    /// Intercepts ICMPv6 Router Solicitations (type 133) from bound MicroVM ports
    /// with an IPv6 binding and returns a valid Router Advertisement (type 134)
    /// advertising the VM's /64 prefix, gateway link-layer address, and 1500 MTU.
    pub fn tryBuildSlaacRaReply(
        self: *const Switch,
        source_id: PortId,
        source_generation: AttachmentGeneration,
        frame: []const u8,
        out_frame: []u8,
    ) ?usize {
        const ICMP_LEN: usize = 16 + 8 + 32 + 8; // RA hdr + SLLAO + Prefix Info + MTU = 64B
        const REPLY_LEN: usize = 14 + 40 + ICMP_LEN; // 118 bytes
        if (out_frame.len < REPLY_LEN) return null;
        if (frame.len < 14 + 40 + 8) return null;

        const port = self.findPortConst(source_id) orelse return null;
        if (port.generation != source_generation or port.config.ipv6_count == 0) return null;
        if (!std.mem.eql(u8, frame[6..12], &port.config.mac)) return null;
        if (std.mem.readInt(u16, frame[12..14], .big) != 0x86DD) return null;

        const ip6 = frame[14..];
        if ((ip6[0] >> 4) != 6 or ip6[6] != 58) return null; // IPv6 + ICMPv6
        const icmp = ip6[40..];
        if (icmp[0] != 133 or icmp[1] != 0) return null; // Router Solicitation

        const server_mac = [6]u8{ 0x02, 0xCA, 0xFE, 0x00, 0x00, 0x01 };
        const server_ll = [16]u8{ 0xFE, 0x80, 0, 0, 0, 0, 0, 0, 0x02, 0xCA, 0xFE, 0xFF, 0xFE, 0x00, 0x00, 0x01 };
        const all_nodes = [16]u8{ 0xFF, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
        const zero_v6: [16]u8 = @splat(0);
        const src_unspec = std.mem.eql(u8, ip6[8..24], &zero_v6);
        const dst_ip6 = if (src_unspec) all_nodes else ip6[8..24].*;

        @memset(out_frame[0..REPLY_LEN], 0);
        // Ethernet
        @memcpy(out_frame[0..6], &port.config.mac);
        @memcpy(out_frame[6..12], &server_mac);
        std.mem.writeInt(u16, out_frame[12..14], 0x86DD, .big);

        // IPv6 header
        const out_ip6 = out_frame[14..54];
        out_ip6[0] = 0x60;
        std.mem.writeInt(u16, out_ip6[4..6], @intCast(ICMP_LEN), .big);
        out_ip6[6] = 58; // ICMPv6
        out_ip6[7] = 255; // Hop limit 255 required by RFC 4861
        @memcpy(out_ip6[8..24], &server_ll);
        @memcpy(out_ip6[24..40], &dst_ip6);

        // ICMPv6 Router Advertisement (64 bytes)
        const out_icmp = out_frame[54 .. 54 + ICMP_LEN];
        out_icmp[0] = 134; // Router Advertisement
        out_icmp[1] = 0;
        out_icmp[4] = 64; // Cur Hop Limit
        out_icmp[5] = 0; // M=0, O=0 (SLAAC)
        std.mem.writeInt(u16, out_icmp[6..8], 1800, .big); // Router Lifetime = 1800s

        // Option 1: Source Link-Layer Address (offset 16, 8 bytes)
        out_icmp[16] = 1;
        out_icmp[17] = 1;
        @memcpy(out_icmp[18..24], &server_mac);

        // Option 3: Prefix Information (offset 24, 32 bytes)
        out_icmp[24] = 3;
        out_icmp[25] = 4; // 4 * 8 = 32 bytes
        out_icmp[26] = 64; // /64 prefix
        out_icmp[27] = 0xC0; // L=1 (on-link), A=1 (autonomous SLAAC)
        std.mem.writeInt(u32, out_icmp[28..32], 86400, .big); // Valid Lifetime
        std.mem.writeInt(u32, out_icmp[32..36], 14400, .big); // Preferred Lifetime
        @memcpy(out_icmp[40..48], port.config.ipv6_addresses[0][0..8]);

        // Option 5: MTU (offset 56, 8 bytes)
        out_icmp[56] = 5;
        out_icmp[57] = 1;
        std.mem.writeInt(u32, out_icmp[60..64], 1500, .big);

        // RFC 4443 ICMPv6 checksum over IPv6 pseudo-header + ICMPv6 message
        var sum: u32 = 0;
        var i: usize = 0;
        while (i < 16) : (i += 2) {
            sum += (@as(u32, server_ll[i]) << 8) | server_ll[i + 1];
            sum += (@as(u32, dst_ip6[i]) << 8) | dst_ip6[i + 1];
        }
        sum += @as(u32, ICMP_LEN);
        sum += 58; // Next Header = ICMPv6
        i = 0;
        while (i < ICMP_LEN) : (i += 2) {
            sum += (@as(u32, out_icmp[i]) << 8) | out_icmp[i + 1];
        }
        while ((sum >> 16) != 0) sum = (sum & 0xFFFF) + (sum >> 16);
        std.mem.writeInt(u16, out_icmp[2..4], @truncate(~sum), .big);

        return REPLY_LEN;
    }

    pub const GATEWAY_MAC = [6]u8{ 0x02, 0xCA, 0xFE, 0x00, 0x00, 0x01 };
    pub const GATEWAY_LINK_LOCAL = [16]u8{ 0xFE, 0x80, 0, 0, 0, 0, 0, 0, 0x02, 0xCA, 0xFE, 0xFF, 0xFE, 0x00, 0x00, 0x01 };

    /// Intercepts ARP requests targeting the virtual gateway IPv4 address for an attached port
    /// and returns a 42-byte Ethernet + ARP Reply pointing at `GATEWAY_MAC`.
    pub fn tryBuildGatewayArpReply(
        self: *const Switch,
        source_id: PortId,
        source_generation: AttachmentGeneration,
        frame: []const u8,
        out_frame: []u8,
    ) ?usize {
        const ARP_FRAME_LEN: usize = 42;
        if (out_frame.len < ARP_FRAME_LEN or frame.len < ARP_FRAME_LEN) return null;

        const port = self.findPortConst(source_id) orelse return null;
        if (port.generation != source_generation or port.config.ipv4_count == 0) return null;
        if (!std.mem.eql(u8, frame[6..12], &port.config.mac)) return null;
        if (std.mem.readInt(u16, frame[12..14], .big) != 0x0806) return null;
        if (std.mem.readInt(u16, frame[14..16], .big) != 1) return null; // Ethernet
        if (std.mem.readInt(u16, frame[16..18], .big) != 0x0800) return null; // IPv4
        if (frame[18] != 6 or frame[19] != 4) return null;
        if (std.mem.readInt(u16, frame[20..22], .big) != 1) return null; // ARP request

        const guest_ip = port.config.ipv4_addresses[0];
        const gw_ip = [4]u8{ guest_ip[0], guest_ip[1], guest_ip[2], if (guest_ip[3] == 1) 254 else 1 };
        if (!std.mem.eql(u8, frame[38..42], &gw_ip)) return null;

        @memcpy(out_frame[0..6], frame[6..12]);
        @memcpy(out_frame[6..12], &GATEWAY_MAC);
        std.mem.writeInt(u16, out_frame[12..14], 0x0806, .big);
        std.mem.writeInt(u16, out_frame[14..16], 1, .big);
        std.mem.writeInt(u16, out_frame[16..18], 0x0800, .big);
        out_frame[18] = 6;
        out_frame[19] = 4;
        std.mem.writeInt(u16, out_frame[20..22], 2, .big); // ARP reply
        @memcpy(out_frame[22..28], &GATEWAY_MAC);
        @memcpy(out_frame[28..32], &gw_ip);
        @memcpy(out_frame[32..38], frame[22..28]);
        @memcpy(out_frame[38..42], frame[28..32]);
        return ARP_FRAME_LEN;
    }

    /// Intercepts ICMPv6 Neighbor Solicitations targeting `GATEWAY_LINK_LOCAL` and returns
    /// an ICMPv6 Neighbor Advertisement (type 136) with Target Link-Layer Address `GATEWAY_MAC`.
    pub fn tryBuildGatewayNdpNaReply(
        self: *const Switch,
        source_id: PortId,
        source_generation: AttachmentGeneration,
        frame: []const u8,
        out_frame: []u8,
    ) ?usize {
        const ICMP_LEN: usize = 24 + 8; // NA header (24B) + TLLAO (8B) = 32B
        const REPLY_LEN: usize = 14 + 40 + ICMP_LEN; // 86B
        if (out_frame.len < REPLY_LEN or frame.len < 14 + 40 + 24) return null;

        const port = self.findPortConst(source_id) orelse return null;
        if (port.generation != source_generation or port.config.ipv6_count == 0) return null;
        if (!std.mem.eql(u8, frame[6..12], &port.config.mac)) return null;
        if (std.mem.readInt(u16, frame[12..14], .big) != 0x86DD) return null;

        const ip6 = frame[14..];
        if ((ip6[0] >> 4) != 6 or ip6[6] != 58) return null;
        const icmp = ip6[40..];
        if (icmp[0] != 135 or icmp[1] != 0) return null; // Neighbor Solicitation
        if (!std.mem.eql(u8, icmp[8..24], &GATEWAY_LINK_LOCAL)) return null;

        const all_nodes = [16]u8{ 0xFF, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
        const zero_v6: [16]u8 = @splat(0);
        const src_unspec = std.mem.eql(u8, ip6[8..24], &zero_v6);
        const dst_ip6 = if (src_unspec) all_nodes else ip6[8..24].*;

        @memset(out_frame[0..REPLY_LEN], 0);
        @memcpy(out_frame[0..6], &port.config.mac);
        @memcpy(out_frame[6..12], &GATEWAY_MAC);
        std.mem.writeInt(u16, out_frame[12..14], 0x86DD, .big);

        const out_ip6 = out_frame[14..54];
        out_ip6[0] = 0x60;
        std.mem.writeInt(u16, out_ip6[4..6], @intCast(ICMP_LEN), .big);
        out_ip6[6] = 58;
        out_ip6[7] = 255;
        @memcpy(out_ip6[8..24], &GATEWAY_LINK_LOCAL);
        @memcpy(out_ip6[24..40], &dst_ip6);

        const out_icmp = out_frame[54 .. 54 + ICMP_LEN];
        out_icmp[0] = 136; // Neighbor Advertisement
        out_icmp[1] = 0;
        out_icmp[4] = if (src_unspec) 0xA0 else 0xE0; // Router + Override (+ Solicited)
        @memcpy(out_icmp[8..24], &GATEWAY_LINK_LOCAL);
        out_icmp[24] = 2; // Target Link-Layer Address option
        out_icmp[25] = 1; // Length = 8 bytes
        @memcpy(out_icmp[26..32], &GATEWAY_MAC);

        var sum: u32 = 0;
        var i: usize = 0;
        while (i < 16) : (i += 2) {
            sum += (@as(u32, GATEWAY_LINK_LOCAL[i]) << 8) | GATEWAY_LINK_LOCAL[i + 1];
            sum += (@as(u32, dst_ip6[i]) << 8) | dst_ip6[i + 1];
        }
        sum += @as(u32, ICMP_LEN);
        sum += 58;
        i = 0;
        while (i < ICMP_LEN) : (i += 2) {
            sum += (@as(u32, out_icmp[i]) << 8) | out_icmp[i + 1];
        }
        while ((sum >> 16) != 0) sum = (sum & 0xFFFF) + (sum >> 16);
        std.mem.writeInt(u16, out_icmp[2..4], @truncate(~sum), .big);

        return REPLY_LEN;
    }

    /// Built-in segment-isolated DNSv4 responder (UDP port 53) for bound MicroVMs.
    /// Resolves `vm<N>` and `vm<N>.catenary.local` (A and AAAA) for ports on the
    /// same segment as the requester; returns NXDOMAIN for unknown or cross-segment names.
    pub fn tryBuildDnsReply(
        self: *const Switch,
        source_id: PortId,
        source_generation: AttachmentGeneration,
        frame: []const u8,
        out_frame: []u8,
    ) ?usize {
        if (frame.len < 14 + 20 + 8 + 12) return null;
        const port = self.findPortConst(source_id) orelse return null;
        if (port.generation != source_generation or port.config.ipv4_count == 0) return null;
        if (!std.mem.eql(u8, frame[6..12], &port.config.mac)) return null;
        if (std.mem.readInt(u16, frame[12..14], .big) != 0x0800) return null;

        const ip = frame[14..];
        const ihl = @as(usize, ip[0] & 0x0F) * 4;
        if ((ip[0] >> 4) != 4 or ihl < 20 or ip[9] != 17 or ip.len < ihl + 8 + 12) return null;

        const src_ip = port.config.ipv4_addresses[0];
        const gw_ip = [4]u8{ src_ip[0], src_ip[1], src_ip[2], if (src_ip[3] == 1) 254 else 1 };
        if (!std.mem.eql(u8, ip[12..16], &src_ip)) return null;
        if (!std.mem.eql(u8, ip[16..20], &gw_ip)) return null;

        const udp = ip[ihl..];
        const src_port = std.mem.readInt(u16, udp[0..2], .big);
        const dst_port = std.mem.readInt(u16, udp[2..4], .big);
        if (dst_port != 53 or src_port == 0) return null;
        const udp_len: usize = std.mem.readInt(u16, udp[4..6], .big);
        if (udp_len < 8 + 12 or udp_len > udp.len) return null;

        const dns = udp[8..udp_len];
        const flags = std.mem.readInt(u16, dns[2..4], .big);
        const qdcount = std.mem.readInt(u16, dns[4..6], .big);
        if ((flags & 0x8000) != 0 or qdcount != 1) return null; // must be single standard query

        // Parse QNAME labels (reject compression pointers in query)
        var pos: usize = 12;
        var label_count: usize = 0;
        var labels: [4][]const u8 = undefined;
        while (pos < dns.len) {
            const llen: usize = dns[pos];
            pos += 1;
            if (llen == 0) break;
            if (llen > 63 or pos + llen > dns.len or label_count >= 4) return null;
            labels[label_count] = dns[pos .. pos + llen];
            label_count += 1;
            pos += llen;
        }
        if (pos + 4 > dns.len or label_count == 0) return null;
        const q_end = pos + 4;
        const qtype = std.mem.readInt(u16, dns[pos..][0..2], .big);
        const qclass = std.mem.readInt(u16, dns[pos + 2 ..][0..2], .big);
        if (qclass != 1) return null; // IN only

        // Match `vm<N>` or `vm<N>.catenary.local`
        var target_vmid: ?PortId = null;
        const suffix_ok = (label_count == 1) or
            (label_count == 3 and std.ascii.eqlIgnoreCase(labels[1], "catenary") and std.ascii.eqlIgnoreCase(labels[2], "local"));
        if (suffix_ok and labels[0].len >= 3 and
            (labels[0][0] == 'v' or labels[0][0] == 'V') and
            (labels[0][1] == 'm' or labels[0][1] == 'M'))
        {
            var parsed_id: u32 = 0;
            var valid_digits = true;
            for (labels[0][2..]) |ch| {
                if (ch < '0' or ch > '9') {
                    valid_digits = false;
                    break;
                }
                parsed_id = parsed_id *% 10 +% (ch - '0');
                if (parsed_id > 65535) {
                    valid_digits = false;
                    break;
                }
            }
            if (valid_digits and parsed_id > 0) target_vmid = parsed_id;
        }

        // Resolve target only if attached on the SAME segment
        var answer_v4: ?[4]u8 = null;
        var answer_v6: ?[16]u8 = null;
        if (target_vmid) |tid| {
            if (self.findPortConst(tid)) |tport| {
                if (tport.config.segment == port.config.segment) {
                    if (qtype == 1 and tport.config.ipv4_count > 0) {
                        answer_v4 = tport.config.ipv4_addresses[0];
                    } else if (qtype == 28 and tport.config.ipv6_count > 0) {
                        answer_v6 = tport.config.ipv6_addresses[0];
                    }
                }
            }
        }

        const rr_len: usize = if (answer_v4 != null) 16 else if (answer_v6 != null) 28 else 0;
        const dns_reply_len = q_end + rr_len;
        const reply_len = 14 + 20 + 8 + dns_reply_len;
        if (reply_len > out_frame.len) return null;

        const server_mac = [6]u8{ 0x02, 0xCA, 0xFE, 0x00, 0x00, 0x01 };
        @memset(out_frame[0..reply_len], 0);

        // Ethernet
        @memcpy(out_frame[0..6], &port.config.mac);
        @memcpy(out_frame[6..12], &server_mac);
        std.mem.writeInt(u16, out_frame[12..14], 0x0800, .big);

        // IPv4
        const out_ip = out_frame[14..34];
        out_ip[0] = 0x45;
        std.mem.writeInt(u16, out_ip[2..4], @intCast(20 + 8 + dns_reply_len), .big);
        out_ip[8] = 64;
        out_ip[9] = 17;
        @memcpy(out_ip[12..16], &gw_ip);
        @memcpy(out_ip[16..20], &src_ip);
        var csum: u32 = 0;
        var wi: usize = 0;
        while (wi < 20) : (wi += 2) {
            csum += (@as(u32, out_ip[wi]) << 8) | out_ip[wi + 1];
        }
        while ((csum >> 16) != 0) csum = (csum & 0xFFFF) + (csum >> 16);
        std.mem.writeInt(u16, out_ip[10..12], @truncate(~csum), .big);

        // UDP
        const out_udp = out_frame[34..42];
        std.mem.writeInt(u16, out_udp[0..2], 53, .big);
        std.mem.writeInt(u16, out_udp[2..4], src_port, .big);
        std.mem.writeInt(u16, out_udp[4..6], @intCast(8 + dns_reply_len), .big);

        // DNS response
        const out_dns = out_frame[42 .. 42 + dns_reply_len];
        @memcpy(out_dns[0..q_end], dns[0..q_end]);
        const rcode: u16 = if (rr_len > 0) 0 else 3; // NOERROR or NXDOMAIN
        const rd_bit: u16 = flags & 0x0100;
        std.mem.writeInt(u16, out_dns[2..4], 0x8400 | rd_bit | rcode, .big); // QR=1, AA=1
        std.mem.writeInt(u16, out_dns[4..6], 1, .big); // QDCOUNT=1
        std.mem.writeInt(u16, out_dns[6..8], if (rr_len > 0) 1 else 0, .big); // ANCOUNT
        std.mem.writeInt(u16, out_dns[8..10], 0, .big);
        std.mem.writeInt(u16, out_dns[10..12], 0, .big);

        if (answer_v4) |a4| {
            const rr = out_dns[q_end .. q_end + 16];
            std.mem.writeInt(u16, rr[0..2], 0xC00C, .big); // pointer to QNAME at offset 12
            std.mem.writeInt(u16, rr[2..4], 1, .big); // A
            std.mem.writeInt(u16, rr[4..6], 1, .big); // IN
            std.mem.writeInt(u32, rr[6..10], 60, .big); // TTL 60s
            std.mem.writeInt(u16, rr[10..12], 4, .big); // RDLENGTH
            @memcpy(rr[12..16], &a4);
        } else if (answer_v6) |a6| {
            const rr = out_dns[q_end .. q_end + 28];
            std.mem.writeInt(u16, rr[0..2], 0xC00C, .big);
            std.mem.writeInt(u16, rr[2..4], 28, .big); // AAAA
            std.mem.writeInt(u16, rr[4..6], 1, .big); // IN
            std.mem.writeInt(u32, rr[6..10], 60, .big); // TTL 60s
            std.mem.writeInt(u16, rr[10..12], 16, .big); // RDLENGTH
            @memcpy(rr[12..28], &a6);
        }

        return reply_len;
    }

    pub fn validateEgressForOverlay(
        self: *const Switch,
        source_id: PortId,
        source_generation: AttachmentGeneration,
        frame: []const u8,
    ) OverlayEgressDecision {
        const source = self.findPortConst(source_id) orelse return .{ .deny = .unknown_source };
        if (source.generation != source_generation) return .{ .deny = .stale_generation };
        const parsed = parseFrame(frame) orelse return .{ .deny = .malformed_frame };
        if (!std.mem.eql(u8, frame[6..12], &source.config.mac)) return .{ .deny = .spoofed_mac };

        if (parsed.kind != .transport) {
            if (validateBootstrapSource(&source.config, parsed)) |deny_reason| {
                return .{ .deny = deny_reason };
            }
            return .{ .allow = .{
                .segment = source.config.segment,
                .policy_revision = source.policy_revision,
                .is_bootstrap = true,
                .ip_version = @intFromEnum(parsed.ip_version),
                .protocol = parsed.protocol,
                .src_ip = parsed.source_ip,
                .dst_ip = parsed.destination_ip,
                .src_port = 0,
                .dst_port = 0,
            } };
        }

        if (!sourceOwnsAddress(&source.config, parsed.ip_version, &parsed.source_ip)) {
            return .{ .deny = .unauthorized_source_address };
        }
        if (!matchesRules(source.config.policy.egress[0..source.config.policy.egress_count], parsed)) {
            return .{ .deny = .egress_denied };
        }

        return .{ .allow = .{
            .segment = source.config.segment,
            .policy_revision = source.policy_revision,
            .is_bootstrap = false,
            .ip_version = @intFromEnum(parsed.ip_version),
            .protocol = parsed.protocol,
            .src_ip = parsed.source_ip,
            .dst_ip = parsed.destination_ip,
            .src_port = parsed.source_port,
            .dst_port = parsed.destination_port,
        } };
    }

    pub fn decideRemoteIngress(
        self: *Switch,
        segment: SegmentId,
        frame: []const u8,
        allow_stateful_return: bool,
    ) Decision {
        const parsed = parseFrame(frame) orelse {
            self.counters.drops[@intFromEnum(DropReason.malformed_frame)] +|= 1;
            return .{ .drop_reason = .malformed_frame };
        };
        if (parsed.kind == .router_discovery) {
            self.counters.drops[@intFromEnum(DropReason.router_message_denied)] +|= 1;
            return .{ .drop_reason = .router_message_denied };
        }

        var result: Decision = .{};
        if (parsed.kind != .transport) {
            for (&self.ports) |*candidate| {
                if (!candidate.active or candidate.config.segment != segment) continue;
                const eligible = switch (parsed.kind) {
                    .arp_request => sourceOwnsAddress(&candidate.config, .ipv4, &parsed.target_ip),
                    .arp_reply => std.mem.eql(u8, &parsed.destination_mac, &candidate.config.mac) and
                        sourceOwnsAddress(&candidate.config, .ipv4, &parsed.target_ip),
                    .ndp_solicit => sourceOwnsAddress(&candidate.config, .ipv6, &parsed.target_ip),
                    .ndp_advert => if (isMulticastMac(&parsed.destination_mac))
                        true
                    else
                        std.mem.eql(u8, &parsed.destination_mac, &candidate.config.mac) and
                            sourceOwnsAddress(&candidate.config, .ipv6, &parsed.destination_ip),
                    else => false,
                };
                if (!eligible) continue;
                if (result.count == result.deliveries.len) break;
                result.deliveries[result.count] = .{
                    .port_id = candidate.config.id,
                    .generation = candidate.generation,
                };
                result.count += 1;
            }
            if (result.count == 0) {
                result.drop_reason = .no_eligible_destination;
                self.counters.drops[@intFromEnum(DropReason.no_eligible_destination)] +|= 1;
            } else {
                self.counters.bootstrap_forwarded +|= 1;
            }
            return result;
        }

        for (&self.ports) |*candidate| {
            if (!candidate.active or candidate.config.segment != segment) continue;
            if (!isMulticastMac(&parsed.destination_mac) and
                !std.mem.eql(u8, &parsed.destination_mac, &candidate.config.mac) and
                hasUnicastDestination(self, segment, &parsed.destination_mac))
            {
                continue;
            }
            if (!destinationOwnsAddress(&candidate.config, parsed.ip_version, &parsed.destination_ip)) continue;
            if (!allow_stateful_return and
                !matchesRules(candidate.config.policy.ingress[0..candidate.config.policy.ingress_count], parsed))
            {
                continue;
            }
            if (result.count == result.deliveries.len) break;
            result.deliveries[result.count] = .{
                .port_id = candidate.config.id,
                .generation = candidate.generation,
            };
            result.count += 1;
        }
        if (result.count == 0) {
            result.drop_reason = .no_eligible_destination;
            self.counters.drops[@intFromEnum(DropReason.no_eligible_destination)] +|= 1;
        } else {
            self.counters.forwarded +|= 1;
        }
        return result;
    }

    pub fn decide(
        self: *const Switch,
        source_id: PortId,
        source_generation: AttachmentGeneration,
        frame: []const u8,
    ) Decision {
        const source = self.findPortConst(source_id) orelse return .{ .drop_reason = .unknown_source };
        if (source.generation != source_generation) return .{ .drop_reason = .stale_generation };
        const parsed = parseFrame(frame) orelse return .{ .drop_reason = .malformed_frame };
        if (!std.mem.eql(u8, frame[6..12], &source.config.mac)) return .{ .drop_reason = .spoofed_mac };
        if (parsed.kind != .transport) return self.decideBootstrap(source, parsed);
        if (!sourceOwnsAddress(&source.config, parsed.ip_version, &parsed.source_ip)) {
            return .{ .drop_reason = .unauthorized_source_address };
        }
        if (!matchesRules(source.config.policy.egress[0..source.config.policy.egress_count], parsed)) {
            return .{ .drop_reason = .egress_denied };
        }

        var result: Decision = .{};
        for (&self.ports) |*candidate| {
            if (!candidate.active or candidate.config.id == source_id or
                candidate.config.segment != source.config.segment)
            {
                continue;
            }
            if (!isMulticastMac(&parsed.destination_mac) and
                !std.mem.eql(u8, &parsed.destination_mac, &candidate.config.mac) and
                hasUnicastDestination(self, source.config.segment, &parsed.destination_mac))
            {
                continue;
            }
            if (!destinationOwnsAddress(&candidate.config, parsed.ip_version, &parsed.destination_ip)) continue;
            if (!matchesRules(candidate.config.policy.ingress[0..candidate.config.policy.ingress_count], parsed)) continue;
            if (result.count == result.deliveries.len) break;
            result.deliveries[result.count] = .{
                .port_id = candidate.config.id,
                .generation = candidate.generation,
            };
            result.count += 1;
        }
        if (result.count == 0) result.drop_reason = .no_eligible_destination;
        return result;
    }

    /// Address-resolution bootstrap (ARP, NDP). These frames carry no
    /// application payload; they are validated against the host-authorised
    /// bindings of the sending port and delivered only to the ports that own
    /// the resolved address (or, for unsolicited advertisements, the segment).
    /// Router advertisements/solicitations are never accepted from guests.
    fn decideBootstrap(self: *const Switch, source: *const Port, parsed: ParsedFrame) Decision {
        const config = &source.config;
        if (validateBootstrapSource(config, parsed)) |deny_reason| {
            return .{ .drop_reason = deny_reason };
        }

        var result: Decision = .{};
        for (&self.ports) |*candidate| {
            if (!candidate.active or candidate.config.id == config.id or
                candidate.config.segment != config.segment)
            {
                continue;
            }
            const eligible = switch (parsed.kind) {
                .arp_request => sourceOwnsAddress(&candidate.config, .ipv4, &parsed.target_ip),
                .arp_reply => std.mem.eql(u8, &parsed.destination_mac, &candidate.config.mac) and
                    sourceOwnsAddress(&candidate.config, .ipv4, &parsed.target_ip),
                .ndp_solicit => sourceOwnsAddress(&candidate.config, .ipv6, &parsed.target_ip),
                .ndp_advert => if (isMulticastMac(&parsed.destination_mac))
                    true
                else
                    std.mem.eql(u8, &parsed.destination_mac, &candidate.config.mac) and
                        sourceOwnsAddress(&candidate.config, .ipv6, &parsed.destination_ip),
                else => false,
            };
            if (!eligible) continue;
            if (result.count == result.deliveries.len) break;
            result.deliveries[result.count] = .{
                .port_id = candidate.config.id,
                .generation = candidate.generation,
            };
            result.count += 1;
        }
        if (result.count == 0) result.drop_reason = .no_eligible_destination;
        return result;
    }

    fn findPort(self: *Switch, id: PortId) ?*Port {
        for (&self.ports) |*port| {
            if (port.active and port.config.id == id) return port;
        }
        return null;
    }

    fn findPortConst(self: *const Switch, id: PortId) ?*const Port {
        for (&self.ports) |*port| {
            if (port.active and port.config.id == id) return port;
        }
        return null;
    }

    fn hasUnicastDestination(self: *const Switch, segment: SegmentId, mac: *const [6]u8) bool {
        for (&self.ports) |*port| {
            if (port.active and port.config.segment == segment and std.mem.eql(u8, &port.config.mac, mac)) return true;
        }
        return false;
    }
};

fn validateBootstrapSource(config: *const PortConfig, parsed: ParsedFrame) ?DropReason {
    switch (parsed.kind) {
        .transport => unreachable,
        .router_discovery => return .router_message_denied,
        .arp_request, .arp_reply => {
            if (!std.mem.eql(u8, &parsed.sender_mac, &config.mac)) return .arp_spoof;
            const zero4: [4]u8 = @splat(0);
            const sender_zero = std.mem.eql(u8, parsed.source_ip[0..4], &zero4);
            if (parsed.kind == .arp_request) {
                if (!std.mem.eql(u8, &parsed.destination_mac, &BROADCAST_MAC)) return .arp_spoof;
                if (!sender_zero and !sourceOwnsAddress(config, .ipv4, &parsed.source_ip)) {
                    return .arp_spoof;
                }
                if (sender_zero and config.ipv4_count == 0) return .arp_spoof;
            } else {
                if (sender_zero or !sourceOwnsAddress(config, .ipv4, &parsed.source_ip)) {
                    return .arp_spoof;
                }
                if (!std.mem.eql(u8, &parsed.target_mac, &parsed.destination_mac)) {
                    return .arp_spoof;
                }
            }
        },
        .ndp_solicit => {
            if (parsed.nd_option_mac) |option| {
                if (!std.mem.eql(u8, &option, &config.mac)) return .neighbor_spoof;
            }
            const unspecified = std.mem.allEqual(u8, &parsed.source_ip, 0);
            if (unspecified) {
                if (!sourceOwnsAddress(config, .ipv6, &parsed.target_ip)) return .neighbor_spoof;
            } else if (!sourceOwnsAddress(config, .ipv6, &parsed.source_ip)) {
                return .neighbor_spoof;
            }
        },
        .ndp_advert => {
            if (parsed.nd_option_mac) |option| {
                if (!std.mem.eql(u8, &option, &config.mac)) return .neighbor_spoof;
            }
            if (!sourceOwnsAddress(config, .ipv6, &parsed.source_ip) or
                !sourceOwnsAddress(config, .ipv6, &parsed.target_ip))
            {
                return .neighbor_spoof;
            }
        },
    }
    return null;
}

fn bindingsForConfig(config: *const PortConfig) AddressBindings {
    return .{
        .ipv4_addresses = config.ipv4_addresses,
        .ipv4_count = config.ipv4_count,
        .ipv6_addresses = config.ipv6_addresses,
        .ipv6_count = config.ipv6_count,
    };
}

fn sameBindings(first: *const AddressBindings, second: *const AddressBindings) bool {
    return first.ipv4_count == second.ipv4_count and
        first.ipv6_count == second.ipv6_count and
        std.mem.eql(u8, std.mem.sliceAsBytes(first.ipv4_addresses[0..first.ipv4_count]), std.mem.sliceAsBytes(second.ipv4_addresses[0..second.ipv4_count])) and
        std.mem.eql(u8, std.mem.sliceAsBytes(first.ipv6_addresses[0..first.ipv6_count]), std.mem.sliceAsBytes(second.ipv6_addresses[0..second.ipv6_count]));
}

fn sameAttachment(existing: *const Port, requested: PortConfig) bool {
    const requested_bindings = bindingsForConfig(&requested);
    return existing.config.segment == requested.segment and
        std.mem.eql(u8, &existing.config.mac, &requested.mac) and
        sameBindings(&existing.initial_bindings, &requested_bindings);
}

fn isUnicastMac(mac: *const [6]u8) bool {
    return mac[0] & 1 == 0 and !isZeroMac(mac);
}

fn isMulticastMac(mac: *const [6]u8) bool {
    return mac[0] & 1 != 0;
}

fn isZeroMac(mac: *const [6]u8) bool {
    return std.mem.eql(u8, mac, &ZERO_MAC);
}

fn validAddresses(config: *const PortConfig) bool {
    for (config.ipv4_addresses[0..config.ipv4_count], 0..) |*address, idx| {
        if (address[0] == 0 or address[0] == 127 or address[0] >= 224) return false;
        for (config.ipv4_addresses[0..idx]) |*previous| {
            if (std.mem.eql(u8, address, previous)) return false;
        }
    }
    for (config.ipv6_addresses[0..config.ipv6_count], 0..) |*address, idx| {
        if (address[0] == 0xFF or std.mem.allEqual(u8, address, 0) or
            std.mem.eql(u8, address, &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 })) return false;
        for (config.ipv6_addresses[0..idx]) |*previous| {
            if (std.mem.eql(u8, address, previous)) return false;
        }
    }
    return true;
}

fn validPolicy(policy: Policy) bool {
    for (policy.ingress[0..policy.ingress_count]) |rule| {
        if (!validRule(rule)) return false;
    }
    for (policy.egress[0..policy.egress_count]) |rule| {
        if (!validRule(rule)) return false;
    }
    return true;
}

const PROTO_ICMP: u8 = 1;
const PROTO_ICMPV6: u8 = 58;

fn sameRule(a: Rule, b: Rule) bool {
    return a.ip_version == b.ip_version and a.protocol == b.protocol and
        std.mem.eql(u8, &a.destination, &b.destination) and
        a.destination_port_first == b.destination_port_first and
        a.destination_port_last == b.destination_port_last;
}

fn isBootstrapFrame(frame: []const u8) bool {
    const parsed = parseFrame(frame) orelse return false;
    return parsed.kind != .transport;
}

fn validRule(rule: Rule) bool {
    if (rule.destination_port_first > rule.destination_port_last) return false;
    switch (rule.protocol) {
        6, 17 => {},
        // ICMP / ICMPv6 echo: matched on destination address only (port range must be 0-0).
        PROTO_ICMP => if (rule.ip_version != .ipv4 or rule.destination_port_last != 0) return false,
        PROTO_ICMPV6 => if (rule.ip_version != .ipv6 or rule.destination_port_last != 0) return false,
        else => return false,
    }
    if (rule.ip_version == .ipv4 and !std.mem.allEqual(u8, rule.destination[4..], 0)) return false;
    return true;
}

fn addressBindingConflicts(existing: *const PortConfig, new: *const PortConfig) bool {
    for (existing.ipv4_addresses[0..existing.ipv4_count]) |*old_address| {
        for (new.ipv4_addresses[0..new.ipv4_count]) |*new_address| {
            if (std.mem.eql(u8, old_address, new_address)) return true;
        }
    }
    for (existing.ipv6_addresses[0..existing.ipv6_count]) |*old_address| {
        for (new.ipv6_addresses[0..new.ipv6_count]) |*new_address| {
            if (std.mem.eql(u8, old_address, new_address)) return true;
        }
    }
    return false;
}

fn parseFrame(frame: []const u8) ?ParsedFrame {
    if (frame.len < 14 or frame.len > MAX_FRAME_SIZE) return null;
    const ether_type = std.mem.readInt(u16, frame[12..14], .big);
    const payload = frame[14..];

    return switch (ether_type) {
        0x0800 => parseIpv4(frame[0..6], payload),
        0x86DD => parseIpv6(frame[0..6], payload),
        0x0806 => parseArp(frame[0..6], payload),
        else => null,
    };
}

/// Ethernet/IPv4 ARP (RFC 826): fixed 28-byte body, request or reply only.
fn parseArp(destination_mac: []const u8, packet: []const u8) ?ParsedFrame {
    if (packet.len < 28) return null;
    if (std.mem.readInt(u16, packet[0..2], .big) != 1 or
        std.mem.readInt(u16, packet[2..4], .big) != 0x0800 or
        packet[4] != 6 or packet[5] != 4)
    {
        return null;
    }
    const op = std.mem.readInt(u16, packet[6..8], .big);
    if (op != 1 and op != 2) return null;
    var result = ParsedFrame{
        .destination_mac = destination_mac[0..6].*,
        .ip_version = .ipv4,
        .source_ip = @splat(0),
        .destination_ip = @splat(0),
        .protocol = 0,
        .destination_port = 0,
        .kind = if (op == 1) .arp_request else .arp_reply,
    };
    @memcpy(result.source_ip[0..4], packet[14..18]);
    @memcpy(&result.target_mac, packet[18..24]);
    @memcpy(result.target_ip[0..4], packet[24..28]);
    result.sender_mac = packet[8..14].*;
    return result;
}

fn parseIpv4(destination_mac: []const u8, packet: []const u8) ?ParsedFrame {
    if (packet.len < 20 or packet[0] >> 4 != 4) return null;
    const header_len = @as(usize, packet[0] & 0x0F) * 4;
    const total_len = std.mem.readInt(u16, packet[2..4], .big);
    if (header_len < 20 or total_len < header_len + 4 or total_len > packet.len) return null;
    const fragment = std.mem.readInt(u16, packet[6..8], .big);
    if (fragment & 0xBFFF != 0) return null;

    const protocol = packet[9];
    const transport = packet[header_len..total_len];
    const ports = parseTransportPorts(protocol, transport) orelse return null;
    var source_ip: [16]u8 = @splat(0);
    var destination_ip: [16]u8 = @splat(0);
    @memcpy(source_ip[0..4], packet[12..16]);
    @memcpy(destination_ip[0..4], packet[16..20]);
    return .{
        .destination_mac = destination_mac[0..6].*,
        .ip_version = .ipv4,
        .source_ip = source_ip,
        .destination_ip = destination_ip,
        .protocol = protocol,
        .source_port = ports.src,
        .destination_port = ports.dst,
    };
}

fn parseIpv6(destination_mac: []const u8, packet: []const u8) ?ParsedFrame {
    if (packet.len < 40 or packet[0] >> 4 != 6) return null;
    const payload_len = std.mem.readInt(u16, packet[4..6], .big);
    if (@as(usize, payload_len) + 40 > packet.len) return null;
    const protocol = packet[6];
    const transport = packet[40 .. 40 + payload_len];
    var source_ip: [16]u8 = undefined;
    var destination_ip: [16]u8 = undefined;
    @memcpy(&source_ip, packet[8..24]);
    @memcpy(&destination_ip, packet[24..40]);
    var result = ParsedFrame{
        .destination_mac = destination_mac[0..6].*,
        .ip_version = .ipv6,
        .source_ip = source_ip,
        .destination_ip = destination_ip,
        .protocol = protocol,
        .source_port = 0,
        .destination_port = 0,
    };
    if (protocol == PROTO_ICMPV6) {
        if (transport.len < 4) return null;
        const icmp_type = transport[0];
        switch (icmp_type) {
            // Echo request / reply: matched on destination address only.
            128, 129 => {
                if (transport.len < 8 or transport[1] != 0) return null;
            },
            // Router solicitation / advertisement: never accepted from a guest port.
            133, 134 => {
                result.kind = .router_discovery;
            },
            // Neighbor solicitation / advertisement (RFC 4861): hop limit 255, code 0.
            135, 136 => {
                if (packet[7] != 255 or transport[1] != 0 or transport.len < 24) return null;
                @memcpy(&result.target_ip, transport[8..24]);
                if (result.target_ip[0] == 0xFF) return null;
                if (!parseNdOptions(transport[24..], if (icmp_type == 135) 1 else 2, &result.nd_option_mac)) return null;
                result.kind = if (icmp_type == 135) .ndp_solicit else .ndp_advert;
            },
            else => return null,
        }
        return result;
    }
    if (protocol != 6 and protocol != 17) return null;
    const ports = parseTransportPorts(protocol, transport) orelse return null;
    result.source_port = ports.src;
    result.destination_port = ports.dst;
    return result;
}

/// NDP options are bounded TLVs in units of 8 bytes; zero-length options are
/// malformed. Returns false for malformed options; `mac` receives the first
/// link-layer address option of `wanted_type` (1 = source, 2 = target).
fn parseNdOptions(options: []const u8, wanted_type: u8, mac: *?[6]u8) bool {
    var offset: usize = 0;
    var count: usize = 0;
    while (offset < options.len) {
        if (options.len - offset < 2 or count >= 8) return false;
        const units = @as(usize, options[offset + 1]);
        if (units == 0 or offset + units * 8 > options.len) return false;
        if (options[offset] == wanted_type and mac.* == null) {
            if (units != 1) return false;
            mac.* = options[offset + 2 ..][0..6].*;
        }
        offset += units * 8;
        count += 1;
    }
    return true;
}

fn parseTransportPorts(protocol: u8, transport: []const u8) ?struct { src: u16, dst: u16 } {
    if (protocol == 6) {
        if (transport.len < 20) return null;
        const header_len = @as(usize, transport[12] >> 4) * 4;
        if (header_len < 20 or header_len > transport.len) return null;
    } else if (protocol == 17) {
        if (transport.len < 8) return null;
        const udp_len = std.mem.readInt(u16, transport[4..6], .big);
        if (udp_len < 8 or udp_len > transport.len) return null;
    } else if (protocol == PROTO_ICMP) {
        // Echo request (8) / reply (0) only.
        if (transport.len < 8 or transport[1] != 0 or (transport[0] != 8 and transport[0] != 0)) return null;
        return .{ .src = 0, .dst = 0 };
    } else {
        return null;
    }
    return .{
        .src = std.mem.readInt(u16, transport[0..2], .big),
        .dst = std.mem.readInt(u16, transport[2..4], .big),
    };
}

fn sourceOwnsAddress(port: *const PortConfig, version: IpVersion, address: *const [16]u8) bool {
    return switch (version) {
        .ipv4 => blk: {
            for (port.ipv4_addresses[0..port.ipv4_count]) |*candidate| {
                if (std.mem.eql(u8, candidate, address[0..4])) break :blk true;
            }
            break :blk false;
        },
        .ipv6 => blk: {
            for (port.ipv6_addresses[0..port.ipv6_count]) |*candidate| {
                if (std.mem.eql(u8, candidate, address)) break :blk true;
            }
            break :blk false;
        },
    };
}

fn destinationOwnsAddress(port: *const PortConfig, version: IpVersion, address: *const [16]u8) bool {
    return sourceOwnsAddress(port, version, address);
}

fn matchesRules(rules: []const Rule, parsed: ParsedFrame) bool {
    for (rules) |rule| {
        if (rule.ip_version == parsed.ip_version and rule.protocol == parsed.protocol and
            std.mem.eql(u8, &rule.destination, &parsed.destination_ip) and
            parsed.destination_port >= rule.destination_port_first and
            parsed.destination_port <= rule.destination_port_last)
        {
            return true;
        }
    }
    return false;
}

test "dual-stack policy requires source egress and destination ingress" {
    var switcher: Switch = .{};
    const source_mac = [_]u8{ 0x02, 0, 0, 0, 0, 1 };
    const target_mac = [_]u8{ 0x02, 0, 0, 0, 0, 2 };
    const source4 = [_]u8{ 10, 0, 0, 1 };
    const target4 = [_]u8{ 10, 0, 0, 2 };
    const source6 = [_]u8{ 0x20, 1, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    const target6 = [_]u8{ 0x20, 1, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2 };
    const source_v4_wide = ip4Wide(source4);
    const target_v4_wide = ip4Wide(target4);
    var source_policy: Policy = .{};
    source_policy.egress[0] = .{ .ip_version = .ipv4, .protocol = 17, .destination = target_v4_wide, .destination_port_first = 53, .destination_port_last = 53 };
    source_policy.egress[1] = .{ .ip_version = .ipv6, .protocol = 17, .destination = target6, .destination_port_first = 53, .destination_port_last = 53 };
    source_policy.egress_count = 2;
    var target_policy: Policy = .{};
    target_policy.ingress[0] = .{ .ip_version = .ipv4, .protocol = 17, .destination = target_v4_wide, .destination_port_first = 53, .destination_port_last = 53 };
    target_policy.ingress[1] = .{ .ip_version = .ipv6, .protocol = 17, .destination = target6, .destination_port_first = 53, .destination_port_last = 53 };
    target_policy.ingress_count = 2;
    const source_generation = switcher.attach(.{
        .id = 1,
        .segment = 7,
        .mac = source_mac,
        .ipv4_addresses = @as([4][4]u8, .{ source4, @splat(0), @splat(0), @splat(0) }),
        .ipv4_count = 1,
        .ipv6_addresses = @as([4][16]u8, .{ source6, @splat(0), @splat(0), @splat(0) }),
        .ipv6_count = 1,
        .policy = source_policy,
    }) orelse return error.TestUnexpectedResult;
    const target_generation = switcher.attach(.{
        .id = 2,
        .segment = 7,
        .mac = target_mac,
        .ipv4_addresses = @as([4][4]u8, .{ target4, @splat(0), @splat(0), @splat(0) }),
        .ipv4_count = 1,
        .ipv6_addresses = @as([4][16]u8, .{ target6, @splat(0), @splat(0), @splat(0) }),
        .ipv6_count = 1,
        .policy = target_policy,
    }) orelse return error.TestUnexpectedResult;

    const ipv4_frame = buildUdpFrame(source_mac, target_mac, 0x0800, &source_v4_wide, &target_v4_wide, 17);
    const ipv4_decision = switcher.decide(1, source_generation, &ipv4_frame);
    try std.testing.expectEqual(@as(usize, 1), ipv4_decision.count);
    try std.testing.expectEqual(@as(PortId, 2), ipv4_decision.deliveries[0].port_id);
    try std.testing.expectEqual(target_generation, ipv4_decision.deliveries[0].generation);

    const ipv6_frame = buildUdpFrame(source_mac, target_mac, 0x86DD, &source6, &target6, 17);
    const ipv6_decision = switcher.decide(1, source_generation, &ipv6_frame);
    try std.testing.expectEqual(@as(usize, 1), ipv6_decision.count);

    try std.testing.expectEqual(
        @as(?u64, 2),
        switcher.replacePolicy(2, target_generation, 1, .{}),
    );
    try std.testing.expectEqual(
        DropReason.no_eligible_destination,
        switcher.decide(1, source_generation, &ipv4_frame).drop_reason,
    );
    try std.testing.expectEqual(
        @as(?u64, 3),
        switcher.replacePolicy(2, target_generation, 2, target_policy),
    );

    var denied_source = ipv4_frame;
    denied_source[26] = 9;
    try std.testing.expectEqual(DropReason.unauthorized_source_address, switcher.decide(1, source_generation, &denied_source).drop_reason);

    var spoofed_mac = ipv4_frame;
    spoofed_mac[11] ^= 1;
    try std.testing.expectEqual(DropReason.spoofed_mac, switcher.decide(1, source_generation, &spoofed_mac).drop_reason);

    var fragmented = ipv4_frame;
    std.mem.writeInt(u16, fragmented[20..22], 0x2000, .big);
    try std.testing.expectEqual(DropReason.malformed_frame, switcher.decide(1, source_generation, &fragmented).drop_reason);

    var reserved_fragment_flag = ipv4_frame;
    std.mem.writeInt(u16, reserved_fragment_flag[20..22], 0x8000, .big);
    try std.testing.expectEqual(
        DropReason.malformed_frame,
        switcher.decide(1, source_generation, &reserved_fragment_flag).drop_reason,
    );

    var truncated_ipv4_packet = ipv4_frame;
    std.mem.writeInt(u16, truncated_ipv4_packet[16..18], 27, .big);
    try std.testing.expectEqual(
        DropReason.malformed_frame,
        switcher.decide(1, source_generation, &truncated_ipv4_packet).drop_reason,
    );

    var oversized_udp_length = ipv4_frame;
    std.mem.writeInt(u16, oversized_udp_length[38..40], 9, .big);
    try std.testing.expectEqual(
        DropReason.malformed_frame,
        switcher.decide(1, source_generation, &oversized_udp_length).drop_reason,
    );

    var ipv6_extension_header = ipv6_frame;
    ipv6_extension_header[20] = 0;
    try std.testing.expectEqual(
        DropReason.malformed_frame,
        switcher.decide(1, source_generation, &ipv6_extension_header).drop_reason,
    );

    try std.testing.expectEqual(DropReason.stale_generation, switcher.decide(1, source_generation + 1, &ipv4_frame).drop_reason);
    try std.testing.expect(switcher.detach(2, target_generation));
    try std.testing.expectEqual(DropReason.no_eligible_destination, switcher.decide(1, source_generation, &ipv4_frame).drop_reason);

    try std.testing.expectEqual(@as(?u64, 1), switcher.policyRevision(1, source_generation));
    try std.testing.expectEqual(@as(?u64, 2), switcher.replacePolicy(1, source_generation, 1, .{}));
    try std.testing.expectEqual(DropReason.egress_denied, switcher.decide(1, source_generation, &ipv4_frame).drop_reason);

    const conflicting_address = switcher.attach(.{
        .id = 3,
        .segment = 7,
        .mac = [_]u8{ 0x02, 0, 0, 0, 0, 3 },
        .ipv4_addresses = @as([4][4]u8, .{ source4, @splat(0), @splat(0), @splat(0) }),
        .ipv4_count = 1,
    });
    try std.testing.expectEqual(@as(?AttachmentGeneration, null), conflicting_address);

    const reattached_generation = switcher.attach(.{
        .id = 2,
        .segment = 7,
        .mac = target_mac,
        .ipv4_addresses = @as([4][4]u8, .{ target4, @splat(0), @splat(0), @splat(0) }),
        .ipv4_count = 1,
        .ipv6_addresses = @as([4][16]u8, .{ target6, @splat(0), @splat(0), @splat(0) }),
        .ipv6_count = 1,
        .policy = target_policy,
    }) orelse return error.TestUnexpectedResult;
    try std.testing.expect(reattached_generation > target_generation);
    try std.testing.expect(!switcher.detach(2, target_generation));
}

test "allowed policy does not bridge isolated segments" {
    var switcher: Switch = .{};
    const source_mac = [_]u8{ 0x02, 0, 0, 0, 0, 1 };
    const target_mac = [_]u8{ 0x02, 0, 0, 0, 0, 2 };
    const source4 = [_]u8{ 10, 0, 0, 1 };
    const target4 = [_]u8{ 10, 0, 0, 2 };
    const source_wide = ip4Wide(source4);
    const target_wide = ip4Wide(target4);
    var source_policy: Policy = .{};
    source_policy.egress[0] = .{
        .ip_version = .ipv4,
        .protocol = 17,
        .destination = target_wide,
        .destination_port_first = 53,
        .destination_port_last = 53,
    };
    source_policy.egress_count = 1;
    var target_policy: Policy = .{};
    target_policy.ingress[0] = .{
        .ip_version = .ipv4,
        .protocol = 17,
        .destination = target_wide,
        .destination_port_first = 53,
        .destination_port_last = 53,
    };
    target_policy.ingress_count = 1;

    const source_generation = switcher.attach(.{
        .id = 1,
        .segment = 1,
        .mac = source_mac,
        .ipv4_addresses = @as([4][4]u8, .{ source4, @splat(0), @splat(0), @splat(0) }),
        .ipv4_count = 1,
        .policy = source_policy,
    }) orelse return error.TestUnexpectedResult;
    _ = switcher.attach(.{
        .id = 2,
        .segment = 2,
        .mac = target_mac,
        .ipv4_addresses = @as([4][4]u8, .{ target4, @splat(0), @splat(0), @splat(0) }),
        .ipv4_count = 1,
        .policy = target_policy,
    }) orelse return error.TestUnexpectedResult;

    const frame = buildUdpFrame(source_mac, target_mac, 0x0800, &source_wide, &target_wide, 17);
    const decision = switcher.decide(1, source_generation, &frame);
    try std.testing.expectEqual(@as(usize, 0), decision.count);
    try std.testing.expectEqual(DropReason.no_eligible_destination, decision.drop_reason);
}

test "unconfigured and invalid switch ports fail closed" {
    var switcher: Switch = .{};
    const source_mac = [_]u8{ 0x02, 0, 0, 0, 0, 1 };
    const target_mac = [_]u8{ 0x02, 0, 0, 0, 0, 2 };
    const source4 = [_]u8{ 10, 0, 0, 1 };
    const target4 = [_]u8{ 10, 0, 0, 2 };
    const source_wide = ip4Wide(source4);
    const target_wide = ip4Wide(target4);
    const frame = buildUdpFrame(source_mac, target_mac, 0x0800, &source_wide, &target_wide, 17);

    const unconfigured_generation = switcher.attach(.{
        .id = 1,
        .segment = 1,
        .mac = source_mac,
    }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(
        DropReason.unauthorized_source_address,
        switcher.decide(1, unconfigured_generation, &frame).drop_reason,
    );

    var invalid_policy: Policy = .{};
    invalid_policy.egress[0] = .{
        .ip_version = .ipv4,
        .protocol = 17,
        .destination = target_wide,
        .destination_port_first = 54,
        .destination_port_last = 53,
    };
    invalid_policy.egress_count = 1;
    try std.testing.expectEqual(@as(?AttachmentGeneration, null), switcher.attach(.{
        .id = 2,
        .segment = 1,
        .mac = target_mac,
        .ipv4_addresses = @as([4][4]u8, .{ target4, @splat(0), @splat(0), @splat(0) }),
        .ipv4_count = 1,
        .policy = invalid_policy,
    }));
    try std.testing.expectEqual(@as(?AttachmentGeneration, null), switcher.attach(.{
        .id = 4,
        .segment = 1,
        .mac = target_mac,
        .ipv4_addresses = @as([4][4]u8, .{ [_]u8{ 0, 0, 0, 0 }, @splat(0), @splat(0), @splat(0) }),
        .ipv4_count = 1,
    }));

    const source_generation = switcher.attach(.{
        .id = 3,
        .segment = 2,
        .mac = source_mac,
        .ipv4_addresses = @as([4][4]u8, .{ source4, @splat(0), @splat(0), @splat(0) }),
        .ipv4_count = 1,
    }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(
        DropReason.egress_denied,
        switcher.decide(3, source_generation, &frame).drop_reason,
    );
}

test "repeated identical attachment requests are idempotent" {
    var switcher: Switch = .{};
    const config = PortConfig{
        .id = 7,
        .segment = 1,
        .mac = .{ 0x02, 0xCA, 0, 0, 0, 7 },
    };
    const first = switcher.attach(config) orelse return error.TestUnexpectedResult;
    var policy: Policy = .{};
    policy.egress[0] = .{
        .ip_version = .ipv4,
        .protocol = 17,
        .destination = @splat(0),
        .destination_port_first = 53,
        .destination_port_last = 53,
    };
    policy.egress_count = 1;
    try std.testing.expectEqual(@as(?u64, 2), switcher.replacePolicy(7, first, 1, policy));
    try std.testing.expectEqual(first, switcher.attach(config).?);
    try std.testing.expectEqual(@as(?u64, 2), switcher.policyRevision(7, first));

    var changed = config;
    changed.segment = 2;
    try std.testing.expectEqual(@as(?AttachmentGeneration, null), switcher.attach(changed));
}

test "address binding replacement revokes policy and preserves attachment retries" {
    var switcher: Switch = .{};
    const initial = PortConfig{
        .id = 7,
        .segment = 1,
        .mac = .{ 0x02, 0xCA, 0, 0, 0, 7 },
    };
    const generation = switcher.attach(initial) orelse return error.TestUnexpectedResult;
    var old_policy: Policy = .{};
    old_policy.egress[0] = .{
        .ip_version = .ipv4,
        .protocol = 17,
        .destination = ip4Wide(.{ 10, 0, 0, 2 }),
        .destination_port_first = 53,
        .destination_port_last = 53,
    };
    old_policy.egress_count = 1;
    try std.testing.expectEqual(@as(?u64, 2), switcher.replacePolicy(7, generation, 1, old_policy));

    const bindings = AddressBindings{
        .ipv4_addresses = .{ .{ 10, 0, 0, 1 }, @splat(0), @splat(0), @splat(0) },
        .ipv4_count = 1,
        .ipv6_addresses = .{ .{ 0x20, 1, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, @splat(0), @splat(0), @splat(0) },
        .ipv6_count = 1,
    };
    try std.testing.expectEqual(@as(u64, 3), try switcher.replaceBindings(7, generation, 2, bindings));
    try std.testing.expectEqual(@as(u64, 3), try switcher.replaceBindings(7, generation, 2, bindings));
    try std.testing.expectEqual(generation, switcher.attach(initial).?);
    try std.testing.expectEqual(@as(?u64, 3), switcher.policyRevision(7, generation));

    const port = switcher.findPortConst(7).?;
    try std.testing.expectEqual(@as(u8, 1), port.config.ipv4_count);
    try std.testing.expectEqual(@as(u8, 1), port.config.ipv6_count);
    try std.testing.expectEqual(@as(u8, 0), port.config.policy.egress_count);
    try std.testing.expectEqual(@as(?u64, 4), switcher.replacePolicy(7, generation, 3, old_policy));
    try std.testing.expectError(error.Stale, switcher.replaceBindings(7, generation, 2, bindings));
    try std.testing.expectEqual(@as(u8, 1), switcher.findPortConst(7).?.config.policy.egress_count);
}

test "address binding replacement rejects stale or conflicting updates atomically" {
    var switcher: Switch = .{};
    const generation = switcher.attach(.{
        .id = 1,
        .segment = 1,
        .mac = .{ 0x02, 0xCA, 0, 0, 0, 1 },
    }) orelse return error.TestUnexpectedResult;
    _ = switcher.attach(.{
        .id = 2,
        .segment = 1,
        .mac = .{ 0x02, 0xCA, 0, 0, 0, 2 },
        .ipv4_addresses = .{ .{ 10, 0, 0, 2 }, @splat(0), @splat(0), @splat(0) },
        .ipv4_count = 1,
    }) orelse return error.TestUnexpectedResult;
    const bindings = AddressBindings{
        .ipv4_addresses = .{ .{ 10, 0, 0, 1 }, @splat(0), @splat(0), @splat(0) },
        .ipv4_count = 1,
    };
    try std.testing.expectError(error.Stale, switcher.replaceBindings(1, generation + 1, 1, bindings));
    try std.testing.expectError(error.Stale, switcher.replaceBindings(1, generation, 2, bindings));
    var invalid = bindings;
    invalid.ipv4_count = 5;
    try std.testing.expectError(error.InvalidBindings, switcher.replaceBindings(1, generation, 1, invalid));
    invalid = bindings;
    invalid.ipv4_addresses[0] = .{ 10, 0, 0, 2 };
    try std.testing.expectError(error.AddressConflict, switcher.replaceBindings(1, generation, 1, invalid));
    invalid = bindings;
    invalid.ipv4_addresses[1] = invalid.ipv4_addresses[0];
    invalid.ipv4_count = 2;
    try std.testing.expectError(error.InvalidBindings, switcher.replaceBindings(1, generation, 1, invalid));
    invalid = bindings;
    invalid.ipv4_addresses[0] = .{ 224, 0, 0, 1 };
    try std.testing.expectError(error.InvalidBindings, switcher.replaceBindings(1, generation, 1, invalid));
    invalid = bindings;
    invalid.ipv6_count = 1;
    invalid.ipv6_addresses[0] = .{ 0xFF, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    try std.testing.expectError(error.InvalidBindings, switcher.replaceBindings(1, generation, 1, invalid));
    try std.testing.expectEqual(@as(?u64, 1), switcher.policyRevision(1, generation));
    try std.testing.expectEqual(@as(u8, 0), switcher.findPortConst(1).?.config.ipv4_count);
    try std.testing.expectEqual(@as(u64, 2), try switcher.replaceBindings(1, generation, 1, bindings));
}

test "updated bindings require fresh explicit ingress and egress policy" {
    var switcher: Switch = .{};
    const source_mac = [_]u8{ 0x02, 0, 0, 0, 0, 1 };
    const target_mac = [_]u8{ 0x02, 0, 0, 0, 0, 2 };
    const source4 = [_]u8{ 10, 0, 0, 1 };
    const target4 = [_]u8{ 10, 0, 0, 2 };
    const source6 = [_]u8{ 0x20, 1, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    const target6 = [_]u8{ 0x20, 1, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2 };
    const source_ip = ip4Wide(source4);
    const target_ip = ip4Wide(target4);
    const source_generation = switcher.attach(.{ .id = 1, .segment = 1, .mac = source_mac }) orelse return error.TestUnexpectedResult;
    const target_generation = switcher.attach(.{ .id = 2, .segment = 1, .mac = target_mac }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 2), try switcher.replaceBindings(1, source_generation, 1, .{
        .ipv4_addresses = .{ source4, @splat(0), @splat(0), @splat(0) },
        .ipv4_count = 1,
        .ipv6_addresses = .{ source6, @splat(0), @splat(0), @splat(0) },
        .ipv6_count = 1,
    }));
    try std.testing.expectEqual(@as(u64, 2), try switcher.replaceBindings(2, target_generation, 1, .{
        .ipv4_addresses = .{ target4, @splat(0), @splat(0), @splat(0) },
        .ipv4_count = 1,
        .ipv6_addresses = .{ target6, @splat(0), @splat(0), @splat(0) },
        .ipv6_count = 1,
    }));
    const frame = buildUdpFrame(source_mac, target_mac, 0x0800, &source_ip, &target_ip, 17);
    const ipv6_frame = buildUdpFrame(source_mac, target_mac, 0x86DD, &source6, &target6, 17);
    try std.testing.expectEqual(DropReason.egress_denied, switcher.decide(1, source_generation, &frame).drop_reason);
    try std.testing.expectEqual(DropReason.egress_denied, switcher.decide(1, source_generation, &ipv6_frame).drop_reason);

    var source_policy: Policy = .{};
    source_policy.egress[0] = .{ .ip_version = .ipv4, .protocol = 17, .destination = target_ip, .destination_port_first = 53, .destination_port_last = 53 };
    source_policy.egress[1] = .{ .ip_version = .ipv6, .protocol = 17, .destination = target6, .destination_port_first = 53, .destination_port_last = 53 };
    source_policy.egress_count = 2;
    var target_policy: Policy = .{};
    target_policy.ingress[0] = source_policy.egress[0];
    target_policy.ingress[1] = source_policy.egress[1];
    target_policy.ingress_count = 2;
    try std.testing.expectEqual(@as(?u64, 3), switcher.replacePolicy(1, source_generation, 2, source_policy));
    try std.testing.expectEqual(DropReason.no_eligible_destination, switcher.decide(1, source_generation, &frame).drop_reason);
    try std.testing.expectEqual(@as(?u64, 3), switcher.replacePolicy(2, target_generation, 2, target_policy));
    try std.testing.expectEqual(@as(usize, 1), switcher.decide(1, source_generation, &frame).count);
    try std.testing.expectEqual(@as(usize, 1), switcher.decide(1, source_generation, &ipv6_frame).count);

    try std.testing.expectEqual(@as(u64, 4), try switcher.replaceBindings(1, source_generation, 3, .{
        .ipv4_addresses = .{ source4, @splat(0), @splat(0), @splat(0) },
        .ipv4_count = 1,
    }));
    try std.testing.expectEqual(DropReason.egress_denied, switcher.decide(1, source_generation, &frame).drop_reason);
}

test "repeated detach after a lost acknowledgement is idempotent" {
    var switcher: Switch = .{};
    try std.testing.expect(!switcher.detach(5, 0));
    try std.testing.expect(!switcher.detach(5, 1));
    const config = PortConfig{
        .id = 5,
        .segment = 1,
        .mac = .{ 0x02, 0xCA, 0, 0, 0, 5 },
    };
    const generation = switcher.attach(config) orelse return error.TestUnexpectedResult;

    try std.testing.expect(switcher.detach(5, generation));
    try std.testing.expect(switcher.detach(5, generation));
    try std.testing.expect(!switcher.detach(5, generation + 1));
    const reattached = switcher.attach(config) orelse return error.TestUnexpectedResult;
    try std.testing.expect(reattached > generation);
    try std.testing.expect(!switcher.detach(5, generation));
}

test "attachment generations cannot alias across reused port slots" {
    var switcher: Switch = .{};
    const first = switcher.attach(.{
        .id = 1,
        .segment = 1,
        .mac = .{ 0x02, 0xCA, 0, 0, 0, 1 },
    }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 1), first);
    try std.testing.expect(switcher.detach(1, first));

    const second = switcher.attach(.{
        .id = 2,
        .segment = 1,
        .mac = .{ 0x02, 0xCA, 0, 0, 0, 2 },
    }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 2), second);
    const reattached = switcher.attach(.{
        .id = 1,
        .segment = 1,
        .mac = .{ 0x02, 0xCA, 0, 0, 0, 1 },
    }) orelse return error.TestUnexpectedResult;

    try std.testing.expectEqual(@as(u64, 3), reattached);
    try std.testing.expect(!switcher.detach(1, first));
    try std.testing.expect(switcher.detach(1, reattached));
}

test "attachment generation exhaustion fails closed" {
    var switcher: Switch = .{ .next_generation = std.math.maxInt(AttachmentGeneration) };
    try std.testing.expect(switcher.attach(.{
        .id = 1,
        .segment = 1,
        .mac = .{ 0x02, 0xCA, 0, 0, 0, 1 },
    }) == null);
    try std.testing.expect(switcher.currentGeneration(1) == null);
}

fn ip4Wide(address: [4]u8) [16]u8 {
    var result: [16]u8 = @splat(0);
    @memcpy(result[0..4], &address);
    return result;
}

fn buildUdpFrame(
    source_mac: [6]u8,
    destination_mac: [6]u8,
    ether_type: u16,
    source_ip: *const [16]u8,
    destination_ip: *const [16]u8,
    version: u8,
) [64]u8 {
    var frame: [64]u8 = @splat(0);
    @memcpy(frame[0..6], &destination_mac);
    @memcpy(frame[6..12], &source_mac);
    std.mem.writeInt(u16, frame[12..14], ether_type, .big);
    if (ether_type == 0x0800) {
        frame[14] = 0x45;
        std.mem.writeInt(u16, frame[16..18], 28, .big);
        frame[23] = 17;
        @memcpy(frame[26..30], source_ip[0..4]);
        @memcpy(frame[30..34], destination_ip[0..4]);
        std.mem.writeInt(u16, frame[34..36], 1000, .big);
        std.mem.writeInt(u16, frame[36..38], 53, .big);
        std.mem.writeInt(u16, frame[38..40], 8, .big);
    } else {
        frame[14] = 0x60;
        std.mem.writeInt(u16, frame[18..20], 8, .big);
        frame[20] = version;
        @memcpy(frame[22..38], source_ip);
        @memcpy(frame[38..54], destination_ip);
        std.mem.writeInt(u16, frame[54..56], 1000, .big);
        std.mem.writeInt(u16, frame[56..58], 53, .big);
        std.mem.writeInt(u16, frame[58..60], 8, .big);
    }
    return frame;
}

fn buildArpFrame(
    op: u16,
    eth_dst: [6]u8,
    eth_src: [6]u8,
    sender_mac: [6]u8,
    sender_ip: [4]u8,
    target_mac: [6]u8,
    target_ip: [4]u8,
) [42]u8 {
    var frame: [42]u8 = @splat(0);
    @memcpy(frame[0..6], &eth_dst);
    @memcpy(frame[6..12], &eth_src);
    std.mem.writeInt(u16, frame[12..14], 0x0806, .big);
    std.mem.writeInt(u16, frame[14..16], 1, .big);
    std.mem.writeInt(u16, frame[16..18], 0x0800, .big);
    frame[18] = 6;
    frame[19] = 4;
    std.mem.writeInt(u16, frame[20..22], op, .big);
    @memcpy(frame[22..28], &sender_mac);
    @memcpy(frame[28..32], &sender_ip);
    @memcpy(frame[32..38], &target_mac);
    @memcpy(frame[38..42], &target_ip);
    return frame;
}

/// Neighbor solicitation (type 135) or advertisement (type 136) with an
/// optional 8-byte link-layer address option; returns the frame length.
fn buildNdFrame(
    buf: *[96]u8,
    icmp_type: u8,
    eth_dst: [6]u8,
    eth_src: [6]u8,
    source_ip: [16]u8,
    destination_ip: [16]u8,
    target: [16]u8,
    option_mac: ?[6]u8,
) usize {
    @memset(buf, 0);
    @memcpy(buf[0..6], &eth_dst);
    @memcpy(buf[6..12], &eth_src);
    std.mem.writeInt(u16, buf[12..14], 0x86DD, .big);
    buf[14] = 0x60;
    const icmp_len: usize = 24 + if (option_mac != null) @as(usize, 8) else 0;
    std.mem.writeInt(u16, buf[18..20], @intCast(icmp_len), .big);
    buf[20] = 58;
    buf[21] = 255;
    @memcpy(buf[22..38], &source_ip);
    @memcpy(buf[38..54], &destination_ip);
    buf[54] = icmp_type;
    @memcpy(buf[62..78], &target);
    if (option_mac) |mac| {
        buf[78] = if (icmp_type == 135) 1 else 2;
        buf[79] = 1;
        @memcpy(buf[80..86], &mac);
    }
    return 54 + icmp_len;
}

const test_mac_a = [_]u8{ 0x02, 0xCA, 0, 0, 0, 1 };
const test_mac_b = [_]u8{ 0x02, 0xCA, 0, 0, 0, 2 };
const test_ip4_a = [_]u8{ 10, 77, 0, 1 };
const test_ip4_b = [_]u8{ 10, 77, 0, 2 };
const test_ip6_a = [_]u8{ 0xFD, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
const test_ip6_b = [_]u8{ 0xFD, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2 };

fn attachDualStackPair(switcher: *Switch) !struct { a: AttachmentGeneration, b: AttachmentGeneration } {
    const a = switcher.attach(.{
        .id = 1,
        .segment = 1,
        .mac = test_mac_a,
        .ipv4_addresses = @as([4][4]u8, .{ test_ip4_a, @splat(0), @splat(0), @splat(0) }),
        .ipv4_count = 1,
        .ipv6_addresses = @as([4][16]u8, .{ test_ip6_a, @splat(0), @splat(0), @splat(0) }),
        .ipv6_count = 1,
    }) orelse return error.TestUnexpectedResult;
    const b = switcher.attach(.{
        .id = 2,
        .segment = 1,
        .mac = test_mac_b,
        .ipv4_addresses = @as([4][4]u8, .{ test_ip4_b, @splat(0), @splat(0), @splat(0) }),
        .ipv4_count = 1,
        .ipv6_addresses = @as([4][16]u8, .{ test_ip6_b, @splat(0), @splat(0), @splat(0) }),
        .ipv6_count = 1,
    }) orelse return error.TestUnexpectedResult;
    return .{ .a = a, .b = b };
}

test "ARP resolves only between bound addresses and rejects forged claims" {
    var switcher: Switch = .{};
    const gen = try attachDualStackPair(&switcher);
    const broadcast: [6]u8 = @splat(0xFF);
    const zero_mac: [6]u8 = @splat(0);

    // Request for B's address from A is delivered only to B.
    const request = buildArpFrame(1, broadcast, test_mac_a, test_mac_a, test_ip4_a, zero_mac, test_ip4_b);
    const decision = switcher.decideCounted(1, gen.a, &request);
    try std.testing.expectEqual(@as(usize, 1), decision.count);
    try std.testing.expectEqual(@as(PortId, 2), decision.deliveries[0].port_id);
    try std.testing.expectEqual(@as(u64, 1), switcher.counters.bootstrap_forwarded);

    // B's reply goes back unicast to A.
    const reply = buildArpFrame(2, test_mac_a, test_mac_b, test_mac_b, test_ip4_b, test_mac_a, test_ip4_a);
    const reply_decision = switcher.decideCounted(2, gen.b, &reply);
    try std.testing.expectEqual(@as(usize, 1), reply_decision.count);
    try std.testing.expectEqual(@as(PortId, 1), reply_decision.deliveries[0].port_id);

    // Address-conflict probe (zero sender) is allowed for a port with a binding.
    const probe = buildArpFrame(1, broadcast, test_mac_a, test_mac_a, .{ 0, 0, 0, 0 }, zero_mac, test_ip4_b);
    try std.testing.expectEqual(@as(usize, 1), switcher.decide(1, gen.a, &probe).count);

    // A claims B's IP, or forges the ARP sender MAC: dropped and counted.
    const claim = buildArpFrame(2, test_mac_b, test_mac_a, test_mac_a, test_ip4_b, test_mac_b, test_ip4_b);
    try std.testing.expectEqual(DropReason.arp_spoof, switcher.decideCounted(1, gen.a, &claim).drop_reason);
    const forged_sender = buildArpFrame(1, broadcast, test_mac_a, test_mac_b, test_ip4_a, zero_mac, test_ip4_b);
    try std.testing.expectEqual(DropReason.arp_spoof, switcher.decideCounted(1, gen.a, &forged_sender).drop_reason);
    try std.testing.expectEqual(@as(u64, 2), switcher.counters.drops[@intFromEnum(DropReason.arp_spoof)]);

    // An unbound port cannot use ARP at all (default-deny).
    var fresh: Switch = .{};
    const lonely = fresh.attach(.{ .id = 3, .segment = 1, .mac = test_mac_a }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(DropReason.arp_spoof, fresh.decide(3, lonely, &request).drop_reason);
}

test "NDP validates solicited and advertised addresses and denies router messages" {
    var switcher: Switch = .{};
    const gen = try attachDualStackPair(&switcher);
    var buf: [96]u8 = undefined;
    const multicast_mac = [_]u8{ 0x33, 0x33, 0xFF, 0, 0, 2 };
    var solicited_node: [16]u8 = .{ 0xFF, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0xFF, 0, 0, 2 };

    const ns_len = buildNdFrame(&buf, 135, multicast_mac, test_mac_a, test_ip6_a, solicited_node, test_ip6_b, test_mac_a);
    const ns = switcher.decideCounted(1, gen.a, buf[0..ns_len]);
    try std.testing.expectEqual(@as(usize, 1), ns.count);
    try std.testing.expectEqual(@as(PortId, 2), ns.deliveries[0].port_id);

    // Solicited advertisement: unicast back to the asker.
    const na_len = buildNdFrame(&buf, 136, test_mac_a, test_mac_b, test_ip6_b, test_ip6_a, test_ip6_b, test_mac_b);
    const na = switcher.decideCounted(2, gen.b, buf[0..na_len]);
    try std.testing.expectEqual(@as(usize, 1), na.count);
    try std.testing.expectEqual(@as(PortId, 1), na.deliveries[0].port_id);

    // DAD for the sender's own bound address is allowed; for someone else's it is not.
    var dad_dst = solicited_node;
    dad_dst[15] = 1;
    dad_dst[13] = 0;
    const dad_len = buildNdFrame(&buf, 135, multicast_mac, test_mac_a, @splat(0), dad_dst, test_ip6_a, null);
    try std.testing.expectEqual(DropReason.no_eligible_destination, switcher.decide(1, gen.a, buf[0..dad_len]).drop_reason);
    const bad_dad_len = buildNdFrame(&buf, 135, multicast_mac, test_mac_a, @splat(0), solicited_node, test_ip6_b, null);
    try std.testing.expectEqual(DropReason.neighbor_spoof, switcher.decide(1, gen.a, buf[0..bad_dad_len]).drop_reason);

    // A advertises B's address, forges the link-layer option, or solicits from a foreign source.
    const claim_len = buildNdFrame(&buf, 136, multicast_mac, test_mac_a, test_ip6_a, test_ip6_b, test_ip6_b, test_mac_a);
    try std.testing.expectEqual(DropReason.neighbor_spoof, switcher.decideCounted(1, gen.a, buf[0..claim_len]).drop_reason);
    const forged_lla_len = buildNdFrame(&buf, 135, multicast_mac, test_mac_a, test_ip6_a, solicited_node, test_ip6_b, test_mac_b);
    try std.testing.expectEqual(DropReason.neighbor_spoof, switcher.decideCounted(1, gen.a, buf[0..forged_lla_len]).drop_reason);
    const foreign_src_len = buildNdFrame(&buf, 135, multicast_mac, test_mac_a, test_ip6_b, solicited_node, test_ip6_b, null);
    try std.testing.expectEqual(DropReason.neighbor_spoof, switcher.decide(1, gen.a, buf[0..foreign_src_len]).drop_reason);
    try std.testing.expectEqual(@as(u64, 2), switcher.counters.drops[@intFromEnum(DropReason.neighbor_spoof)]);

    // Hop limit other than 255 is malformed; router advertisements are denied.
    const bad_hop_len = buildNdFrame(&buf, 135, multicast_mac, test_mac_a, test_ip6_a, solicited_node, test_ip6_b, null);
    buf[21] = 64;
    try std.testing.expectEqual(DropReason.malformed_frame, switcher.decide(1, gen.a, buf[0..bad_hop_len]).drop_reason);
    solicited_node = .{ 0xFF, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    const ra_len = buildNdFrame(&buf, 134, test_mac_b, test_mac_a, test_ip6_a, solicited_node, @splat(0), null);
    try std.testing.expectEqual(DropReason.router_message_denied, switcher.decideCounted(1, gen.a, buf[0..ra_len]).drop_reason);
}

test "operator rules are bounded, revisioned, and default-deny until added" {
    var switcher: Switch = .{};
    const gen = try attachDualStackPair(&switcher);
    const src = ip4Wide(test_ip4_a);
    const dst = ip4Wide(test_ip4_b);
    const frame = buildUdpFrame(test_mac_a, test_mac_b, 0x0800, &src, &dst, 17);
    try std.testing.expectEqual(DropReason.egress_denied, switcher.decideCounted(1, gen.a, &frame).drop_reason);

    const rule: Rule = .{ .ip_version = .ipv4, .protocol = 17, .destination = dst, .destination_port_first = 53, .destination_port_last = 53 };
    try std.testing.expectEqual(@as(u64, 2), try switcher.addRule(1, gen.a, 1, .egress, rule));
    // Egress alone is not enough: the destination also needs an ingress rule.
    try std.testing.expectEqual(DropReason.no_eligible_destination, switcher.decide(1, gen.a, &frame).drop_reason);
    try std.testing.expectEqual(@as(u64, 2), try switcher.addRule(2, gen.b, 1, .ingress, rule));
    try std.testing.expectEqual(@as(usize, 1), switcher.decideCounted(1, gen.a, &frame).count);
    try std.testing.expectEqual(@as(u64, 1), switcher.counters.forwarded);

    // Stale revision, duplicate, invalid rules are rejected without changes.
    try std.testing.expectError(error.Stale, switcher.addRule(1, gen.a, 1, .egress, rule));
    try std.testing.expectError(error.Duplicate, switcher.addRule(1, gen.a, 2, .egress, rule));
    var bad = rule;
    bad.protocol = 47;
    try std.testing.expectError(error.Invalid, switcher.addRule(1, gen.a, 2, .egress, bad));
    try std.testing.expectError(error.Stale, switcher.addRule(1, gen.a + 99, 2, .egress, rule));

    // Rule capacity is bounded.
    var port: u16 = 1000;
    var revision: u64 = 2;
    while (revision - 2 < MAX_RULES_PER_DIRECTION - 1) : (revision += 1) {
        var extra = rule;
        extra.destination_port_first = port;
        extra.destination_port_last = port;
        port += 1;
        try std.testing.expectEqual(revision + 1, try switcher.addRule(1, gen.a, revision, .egress, extra));
    }
    var overflow = rule;
    overflow.destination_port_first = 2000;
    overflow.destination_port_last = 2000;
    try std.testing.expectError(error.Full, switcher.addRule(1, gen.a, revision, .egress, overflow));

    // Clearing restores default-deny in both directions at a new revision.
    try std.testing.expectEqual(revision + 1, try switcher.clearRules(1, gen.a, revision));
    try std.testing.expectEqual(DropReason.egress_denied, switcher.decide(1, gen.a, &frame).drop_reason);
    try std.testing.expectError(error.Stale, switcher.clearRules(1, gen.a, revision));
}

test "ICMP echo is classified by destination address and spoofed sources are dropped" {
    var switcher: Switch = .{};
    const gen = try attachDualStackPair(&switcher);
    var frame: [64]u8 = @splat(0);
    @memcpy(frame[0..6], &test_mac_b);
    @memcpy(frame[6..12], &test_mac_a);
    std.mem.writeInt(u16, frame[12..14], 0x0800, .big);
    frame[14] = 0x45;
    std.mem.writeInt(u16, frame[16..18], 28, .big);
    frame[23] = 1;
    @memcpy(frame[26..30], &test_ip4_a);
    @memcpy(frame[30..34], &test_ip4_b);
    frame[34] = 8;

    const dst = ip4Wide(test_ip4_b);
    const rule: Rule = .{ .ip_version = .ipv4, .protocol = 1, .destination = dst, .destination_port_first = 0, .destination_port_last = 0 };
    _ = try switcher.addRule(1, gen.a, 1, .egress, rule);
    _ = try switcher.addRule(2, gen.b, 1, .ingress, rule);
    try std.testing.expectEqual(@as(usize, 1), switcher.decide(1, gen.a, frame[0..42]).count);

    // Forged IP source, forged MAC source, and a port-ranged ICMP rule are all rejected.
    var forged_ip = frame;
    forged_ip[29] = 9;
    try std.testing.expectEqual(DropReason.unauthorized_source_address, switcher.decide(1, gen.a, forged_ip[0..42]).drop_reason);
    var forged_mac = frame;
    forged_mac[11] = 0x77;
    try std.testing.expectEqual(DropReason.spoofed_mac, switcher.decide(1, gen.a, forged_mac[0..42]).drop_reason);
    var ranged = rule;
    ranged.destination_port_last = 5;
    try std.testing.expectError(error.Invalid, switcher.addRule(1, gen.a, 2, .egress, ranged));
}

test "virtual_switch: phase23 overlay egress validation and remote ingress policy/stateful return" {
    var sw_a: Switch = .{};
    var sw_b: Switch = .{};
    const mac_a = [_]u8{ 0x02, 0xCA, 0, 0, 0, 1 };
    const mac_b = [_]u8{ 0x02, 0xCA, 0, 0, 0, 2 };
    const ip4_a = [_]u8{ 10, 77, 0, 1 };
    const ip4_b = [_]u8{ 10, 77, 0, 2 };
    const wide_a = ip4Wide(ip4_a);
    const wide_b = ip4Wide(ip4_b);

    var pol_a: Policy = .{};
    pol_a.egress[0] = .{ .ip_version = .ipv4, .protocol = 17, .destination = wide_b, .destination_port_first = 53, .destination_port_last = 53 };
    pol_a.egress_count = 1;

    var pol_b: Policy = .{};
    pol_b.ingress[0] = .{ .ip_version = .ipv4, .protocol = 17, .destination = wide_b, .destination_port_first = 53, .destination_port_last = 53 };
    pol_b.ingress_count = 1;

    const gen_a = sw_a.attach(.{
        .id = 1,
        .segment = 1,
        .mac = mac_a,
        .ipv4_addresses = .{ ip4_a, @splat(0), @splat(0), @splat(0) },
        .ipv4_count = 1,
        .policy = pol_a,
    }) orelse return error.TestUnexpectedResult;

    _ = sw_b.attach(.{
        .id = 2,
        .segment = 1,
        .mac = mac_b,
        .ipv4_addresses = .{ ip4_b, @splat(0), @splat(0), @splat(0) },
        .ipv4_count = 1,
        .policy = pol_b,
    }) orelse return error.TestUnexpectedResult;

    const fwd_frame = buildUdpFrame(mac_a, mac_b, 0x0800, &wide_a, &wide_b, 17);
    // Local switch has no remote port 2 -> decide() returns no_eligible_destination,
    // while validateEgressForOverlay() authorizes it for remote node delivery.
    try std.testing.expectEqual(DropReason.no_eligible_destination, sw_a.decideCounted(1, gen_a, &fwd_frame).drop_reason);
    const egress = sw_a.validateEgressForOverlay(1, gen_a, &fwd_frame);
    try std.testing.expect(egress == .allow);
    try std.testing.expectEqual(@as(SegmentId, 1), egress.allow.segment);

    // Remote switch accepts permitted ingress
    const ing_ok = sw_b.decideRemoteIngress(egress.allow.segment, &fwd_frame, false);
    try std.testing.expectEqual(@as(usize, 1), ing_ok.count);
    try std.testing.expectEqual(@as(PortId, 2), ing_ok.deliveries[0].port_id);

    // Different segment is isolated
    try std.testing.expectEqual(@as(usize, 0), sw_b.decideRemoteIngress(99, &fwd_frame, false).count);

    // Stateful return traffic delivered to A even without explicit ingress rule on A when allow_stateful_return=true
    const rev_frame = buildUdpFrame(mac_b, mac_a, 0x0800, &wide_b, &wide_a, 17);
    try std.testing.expectEqual(@as(usize, 0), sw_a.decideRemoteIngress(1, &rev_frame, false).count);
    try std.testing.expectEqual(@as(usize, 1), sw_a.decideRemoteIngress(1, &rev_frame, true).count);
}

test "virtual_switch built-in DHCPv4 responder issues OFFER and ACK for bound VM and rejects spoofed MAC" {
    var sw = Switch{};
    const mac = [6]u8{ 0x02, 0xCA, 0x00, 0x00, 0x00, 0x05 };
    const ip = [4]u8{ 10, 77, 0, 5 };
    var cfg = PortConfig{
        .id = 5,
        .segment = 1,
        .mac = mac,
        .ipv4_count = 1,
    };
    cfg.ipv4_addresses[0] = ip;
    const gen = sw.attach(cfg) orelse return error.TestUnexpectedResult;

    // Craft a minimal DHCPDISCOVER (UDP 68 -> 67)
    var req: [14 + 20 + 8 + 244]u8 = @splat(0);
    @memset(req[0..6], 0xFF);
    @memcpy(req[6..12], &mac);
    std.mem.writeInt(u16, req[12..14], 0x0800, .big);
    req[14] = 0x45;
    req[14 + 9] = 17;
    std.mem.writeInt(u16, req[34..36], 68, .big);
    std.mem.writeInt(u16, req[36..38], 67, .big);
    req[42] = 1; // BOOTREQUEST
    req[43] = 1; // Ethernet
    req[44] = 6; // MAC len
    std.mem.writeInt(u32, req[46..50], 0xCAFE_BEEF, .big); // xid
    @memcpy(req[42 + 28 .. 42 + 34], &mac);
    req[42 + 236] = 99;
    req[42 + 237] = 130;
    req[42 + 238] = 83;
    req[42 + 239] = 99;
    req[42 + 240] = 53;
    req[42 + 241] = 1;
    req[42 + 242] = 1; // DHCPDISCOVER
    req[42 + 243] = 255;

    var reply: [384]u8 = undefined;
    const offer_len = sw.tryBuildDhcpv4Reply(5, gen, &req, &reply) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 318), offer_len);
    try std.testing.expectEqualSlices(u8, &mac, reply[0..6]);
    try std.testing.expectEqual(@as(u8, 2), reply[42]); // BOOTREPLY
    try std.testing.expectEqual(@as(u32, 0xCAFE_BEEF), std.mem.readInt(u32, reply[46..50], .big));
    try std.testing.expectEqualSlices(u8, &ip, reply[42 + 16 .. 42 + 20]); // yiaddr
    try std.testing.expectEqual(@as(u8, 2), reply[42 + 242]); // DHCPOFFER

    // Switch to DHCPREQUEST -> expects DHCPACK (5)
    req[42 + 242] = 3;
    const ack_len = sw.tryBuildDhcpv4Reply(5, gen, &req, &reply) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 318), ack_len);
    try std.testing.expectEqual(@as(u8, 5), reply[42 + 242]); // DHCPACK

    // Spoofed chaddr MAC must be rejected
    req[42 + 33] ^= 0xFF;
    try std.testing.expectEqual(@as(?usize, null), sw.tryBuildDhcpv4Reply(5, gen, &req, &reply));
}

test "virtual_switch built-in ICMPv6 SLAAC RA and segment-isolated DNS A/AAAA responder" {
    var sw = Switch{};
    const mac1 = [6]u8{ 0x02, 0xCA, 0x00, 0x00, 0x00, 0x01 };
    const mac2 = [6]u8{ 0x02, 0xCA, 0x00, 0x00, 0x00, 0x02 };
    const mac3 = [6]u8{ 0x02, 0xCA, 0x00, 0x00, 0x00, 0x03 };
    const v6_1 = [16]u8{ 0xFD, 0x00, 0x00, 0x10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    const v6_2 = [16]u8{ 0xFD, 0x00, 0x00, 0x10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2 };
    const v6_3 = [16]u8{ 0xFD, 0x00, 0x00, 0x99, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3 };

    var cfg1 = PortConfig{ .id = 1, .segment = 1, .mac = mac1, .ipv4_count = 1, .ipv6_count = 1 };
    cfg1.ipv4_addresses[0] = .{ 10, 77, 0, 1 };
    cfg1.ipv6_addresses[0] = v6_1;
    const gen1 = sw.attach(cfg1) orelse return error.TestUnexpectedResult;

    var cfg2 = PortConfig{ .id = 2, .segment = 1, .mac = mac2, .ipv4_count = 1, .ipv6_count = 1 };
    cfg2.ipv4_addresses[0] = .{ 10, 77, 0, 2 };
    cfg2.ipv6_addresses[0] = v6_2;
    _ = sw.attach(cfg2) orelse return error.TestUnexpectedResult;

    // VM 3 is on a DIFFERENT segment (2) and must not be resolvable by VM 1
    var cfg3 = PortConfig{ .id = 3, .segment = 2, .mac = mac3, .ipv4_count = 1, .ipv6_count = 1 };
    cfg3.ipv4_addresses[0] = .{ 10, 77, 0, 3 };
    cfg3.ipv6_addresses[0] = v6_3;
    _ = sw.attach(cfg3) orelse return error.TestUnexpectedResult;

    // 1. ICMPv6 Router Solicitation -> Router Advertisement
    var rs: [14 + 40 + 8]u8 = @splat(0);
    @memcpy(rs[6..12], &mac1);
    std.mem.writeInt(u16, rs[12..14], 0x86DD, .big);
    rs[14] = 0x60;
    rs[14 + 6] = 58; // ICMPv6
    rs[14 + 7] = 255;
    rs[54] = 133; // Router Solicitation

    var reply: [512]u8 = undefined;
    const ra_len = sw.tryBuildSlaacRaReply(1, gen1, &rs, &reply) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 118), ra_len);
    try std.testing.expectEqual(@as(u8, 255), reply[14 + 7]); // Hop Limit 255
    try std.testing.expectEqual(@as(u8, 134), reply[54]); // Router Advertisement
    try std.testing.expectEqualSlices(u8, v6_1[0..8], reply[54 + 40 .. 54 + 48]); // /64 prefix

    // 2. DNS A query for vm2.catenary.local -> 10.77.0.2
    const vm1_ip = [4]u8{ 10, 77, 0, 1 };
    const gw_ip = [4]u8{ 10, 77, 0, 254 }; // since VM1 is .1, gateway is .254
    const buildDnsQuery = struct {
        fn build(src_mac: [6]u8, src_ip: [4]u8, dst_ip: [4]u8, name_wire: []const u8, qtype: u16, out: []u8) usize {
            const dns_len = 12 + name_wire.len + 4;
            const total = 14 + 20 + 8 + dns_len;
            @memset(out[0..total], 0);
            @memcpy(out[6..12], &src_mac);
            std.mem.writeInt(u16, out[12..14], 0x0800, .big);
            out[14] = 0x45;
            out[14 + 9] = 17;
            @memcpy(out[14 + 12 .. 14 + 16], &src_ip);
            @memcpy(out[14 + 16 .. 14 + 20], &dst_ip);
            std.mem.writeInt(u16, out[34..36], 54321, .big);
            std.mem.writeInt(u16, out[36..38], 53, .big);
            std.mem.writeInt(u16, out[38..40], @intCast(8 + dns_len), .big);
            std.mem.writeInt(u16, out[42..44], 0x1234, .big);
            std.mem.writeInt(u16, out[44..46], 0x0100, .big); // RD=1
            std.mem.writeInt(u16, out[46..48], 1, .big); // QDCOUNT=1
            @memcpy(out[54 .. 54 + name_wire.len], name_wire);
            std.mem.writeInt(u16, out[54 + name_wire.len ..][0..2], qtype, .big);
            std.mem.writeInt(u16, out[54 + name_wire.len + 2 ..][0..2], 1, .big);
            return total;
        }
    }.build;

    var qbuf: [256]u8 = undefined;
    const vm2_wire = "\x03vm2\x08catenary\x05local\x00";
    const q_a_len = buildDnsQuery(mac1, vm1_ip, gw_ip, vm2_wire, 1, &qbuf);
    const r_a_len = sw.tryBuildDnsReply(1, gen1, qbuf[0..q_a_len], &reply) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, reply[42 + 6 .. 42 + 8], .big)); // ANCOUNT=1
    try std.testing.expectEqualSlices(u8, &[_]u8{ 10, 77, 0, 2 }, reply[r_a_len - 4 .. r_a_len]);

    // 3. DNS AAAA query for vm2.catenary.local -> fd00:10::2
    const q_aaaa_len = buildDnsQuery(mac1, vm1_ip, gw_ip, vm2_wire, 28, &qbuf);
    const r_aaaa_len = sw.tryBuildDnsReply(1, gen1, qbuf[0..q_aaaa_len], &reply) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, reply[42 + 6 .. 42 + 8], .big));
    try std.testing.expectEqualSlices(u8, &v6_2, reply[r_aaaa_len - 16 .. r_aaaa_len]);

    // 4. Cross-segment vm3.catenary.local must return NXDOMAIN (RCODE=3, ANCOUNT=0)
    const vm3_wire = "\x03vm3\x08catenary\x05local\x00";
    const q_xseg_len = buildDnsQuery(mac1, vm1_ip, gw_ip, vm3_wire, 1, &qbuf);
    _ = sw.tryBuildDnsReply(1, gen1, qbuf[0..q_xseg_len], &reply) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 3), std.mem.readInt(u16, reply[42 + 2 .. 42 + 4], .big) & 0x000F);
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, reply[42 + 6 .. 42 + 8], .big));
}

// ---------------------------------------------------------------------------
// Policy-Enforced Stateful NAT44 Gateway (External Uplink Translation)
// ---------------------------------------------------------------------------

pub const MAX_NAT44_ENTRIES: usize = 64;

pub const Nat44Entry = struct {
    active: bool = false,
    vmid: PortId = 0,
    generation: AttachmentGeneration = 0,
    proto: u8 = 0,
    int_mac: [6]u8 = @splat(0),
    int_ip: [4]u8 = @splat(0),
    int_port: u16 = 0,
    ext_port: u16 = 0,
    remote_ip: [4]u8 = @splat(0),
    remote_port: u16 = 0,
    last_used_tick: u64 = 0,
};

pub const Nat44IngressResult = struct {
    vmid: PortId,
    len: usize,
};

fn computeIpv4Checksum(hdr: []const u8) u16 {
    var sum: u32 = 0;
    var i: usize = 0;
    while (i + 1 < hdr.len) : (i += 2) {
        if (i == 10) continue; // skip checksum field
        sum += (@as(u32, hdr[i]) << 8) | hdr[i + 1];
    }
    while ((sum >> 16) != 0) sum = (sum & 0xFFFF) + (sum >> 16);
    return @truncate(~sum);
}

fn computeIpv4TransportChecksum(src_ip: [4]u8, dst_ip: [4]u8, proto: u8, payload: []const u8, csum_off: usize) u16 {
    var sum: u32 = 0;
    sum += (@as(u32, src_ip[0]) << 8) | src_ip[1];
    sum += (@as(u32, src_ip[2]) << 8) | src_ip[3];
    sum += (@as(u32, dst_ip[0]) << 8) | dst_ip[1];
    sum += (@as(u32, dst_ip[2]) << 8) | dst_ip[3];
    sum += @as(u32, proto);
    sum += @as(u32, @intCast(payload.len));

    var i: usize = 0;
    while (i + 1 < payload.len) : (i += 2) {
        if (i == csum_off) continue;
        sum += (@as(u32, payload[i]) << 8) | payload[i + 1];
    }
    if ((payload.len & 1) != 0) {
        sum += @as(u32, payload[payload.len - 1]) << 8;
    }
    while ((sum >> 16) != 0) sum = (sum & 0xFFFF) + (sum >> 16);
    const res: u16 = @truncate(~sum);
    if (proto == 17 and res == 0) return 0xFFFF;
    return res;
}

pub const Nat44Table = struct {
    entries: [MAX_NAT44_ENTRIES]Nat44Entry = @splat(.{}),
    next_port: u16 = 40000,

    pub fn revokeVm(self: *Nat44Table, vmid: PortId) void {
        for (&self.entries) |*e| {
            if (e.active and e.vmid == vmid) e.* = .{};
        }
    }

    pub fn activeCount(self: *const Nat44Table) usize {
        var n: usize = 0;
        for (self.entries) |e| {
            if (e.active) n += 1;
        }
        return n;
    }

    fn allocPort(self: *Nat44Table, proto: u8) u16 {
        var attempts: usize = 0;
        while (attempts < 20000) : (attempts += 1) {
            const candidate = self.next_port;
            self.next_port = if (self.next_port >= 59999) 40000 else self.next_port + 1;
            var in_use = false;
            for (self.entries) |e| {
                if (e.active and e.proto == proto and e.ext_port == candidate) {
                    in_use = true;
                    break;
                }
            }
            if (!in_use) return candidate;
        }
        return self.next_port;
    }

    /// Policy-gated egress SNAT: only translates IPv4 UDP/TCP frames that pass
    /// `sw.validateEgressForOverlay()` (default-deny enforced).
    pub fn translateEgress(
        self: *Nat44Table,
        sw: *const Switch,
        vmid: PortId,
        generation: AttachmentGeneration,
        ext_mac: [6]u8,
        ext_ip: [4]u8,
        gw_mac: [6]u8,
        frame: []const u8,
        out_frame: []u8,
        now_tick: u64,
    ) ?usize {
        if (frame.len < 14 + 20 + 8 or frame.len > out_frame.len) return null;
        const allow = switch (sw.validateEgressForOverlay(vmid, generation, frame)) {
            .allow => |a| a,
            .deny => return null,
        };
        if (allow.is_bootstrap or allow.ip_version != 4) return null;
        if (allow.protocol != 6 and allow.protocol != 17) return null;

        const ip = frame[14..];
        const ihl = @as(usize, ip[0] & 0x0F) * 4;
        const total_len: usize = std.mem.readInt(u16, ip[2..4], .big);
        if (ihl < 20 or total_len < ihl + 8 or 14 + total_len > frame.len) return null;
        if (ip[8] <= 1) return null; // TTL expired
        const min_l4: usize = if (allow.protocol == 6) 20 else 8;
        if (total_len < ihl + min_l4) return null;

        const int_ip = ip[12..16].*;
        const remote_ip = ip[16..20].*;
        if (remote_ip[0] == 255 or (remote_ip[0] >= 224 and remote_ip[0] <= 239)) return null;
        const l4 = ip[ihl..total_len];
        const int_port = std.mem.readInt(u16, l4[0..2], .big);
        const remote_port = std.mem.readInt(u16, l4[2..4], .big);
        if (int_port == 0 or remote_port == 0) return null;

        // Find existing mapping or allocate/evict oldest
        var slot_idx: ?usize = null;
        var oldest_idx: usize = 0;
        var oldest_tick: u64 = std.math.maxInt(u64);
        for (&self.entries, 0..) |*e, idx| {
            if (e.active) {
                if (e.vmid == vmid and e.generation == generation and e.proto == allow.protocol and
                    std.mem.eql(u8, &e.int_ip, &int_ip) and e.int_port == int_port and
                    std.mem.eql(u8, &e.remote_ip, &remote_ip) and e.remote_port == remote_port)
                {
                    e.last_used_tick = now_tick;
                    slot_idx = idx;
                    break;
                }
                if (e.last_used_tick < oldest_tick) {
                    oldest_tick = e.last_used_tick;
                    oldest_idx = idx;
                }
            } else if (slot_idx == null) {
                slot_idx = idx;
            }
        }
        const chosen = slot_idx orelse oldest_idx;
        if (!self.entries[chosen].active or self.entries[chosen].vmid != vmid or self.entries[chosen].int_port != int_port or
            self.entries[chosen].proto != allow.protocol or !std.mem.eql(u8, &self.entries[chosen].remote_ip, &remote_ip) or
            self.entries[chosen].remote_port != remote_port)
        {
            self.entries[chosen] = .{
                .active = true,
                .vmid = vmid,
                .generation = generation,
                .proto = allow.protocol,
                .int_mac = frame[6..12].*,
                .int_ip = int_ip,
                .int_port = int_port,
                .ext_port = self.allocPort(allow.protocol),
                .remote_ip = remote_ip,
                .remote_port = remote_port,
                .last_used_tick = now_tick,
            };
        }
        const ext_port = self.entries[chosen].ext_port;

        @memcpy(out_frame[0..frame.len], frame);
        @memcpy(out_frame[0..6], &gw_mac);
        @memcpy(out_frame[6..12], &ext_mac);
        out_frame[14 + 8] = ip[8] - 1; // decrement TTL
        @memcpy(out_frame[14 + 12 .. 14 + 16], &ext_ip);
        std.mem.writeInt(u16, out_frame[14 + 10 .. 14 + 12], computeIpv4Checksum(out_frame[14 .. 14 + ihl]), .big);

        const out_l4 = out_frame[14 + ihl .. 14 + total_len];
        std.mem.writeInt(u16, out_l4[0..2], ext_port, .big);
        const csum_off: usize = if (allow.protocol == 6) 16 else 6;
        const l4_csum = computeIpv4TransportChecksum(ext_ip, remote_ip, allow.protocol, out_l4, csum_off);
        std.mem.writeInt(u16, out_l4[csum_off..][0..2], l4_csum, .big);

        return frame.len;
    }

    /// Stateful return DNAT for external IPv4 UDP/TCP replies matching an active NAT44 flow.
    pub fn translateIngress(
        self: *Nat44Table,
        sw: *const Switch,
        ext_ip: [4]u8,
        frame: []const u8,
        out_frame: []u8,
        now_tick: u64,
    ) ?Nat44IngressResult {
        if (frame.len < 14 + 20 + 8 or frame.len > out_frame.len) return null;
        if (std.mem.readInt(u16, frame[12..14], .big) != 0x0800) return null;
        const ip = frame[14..];
        const ihl = @as(usize, ip[0] & 0x0F) * 4;
        const total_len: usize = std.mem.readInt(u16, ip[2..4], .big);
        if ((ip[0] >> 4) != 4 or ihl < 20 or total_len < ihl + 8 or 14 + total_len > frame.len) return null;
        const proto = ip[9];
        if (proto != 6 and proto != 17) return null;
        const min_l4: usize = if (proto == 6) 20 else 8;
        if (total_len < ihl + min_l4) return null;
        if (!std.mem.eql(u8, ip[16..20], &ext_ip)) return null;

        const remote_ip = ip[12..16].*;
        const l4 = ip[ihl..total_len];
        const remote_port = std.mem.readInt(u16, l4[0..2], .big);
        const dst_port = std.mem.readInt(u16, l4[2..4], .big);

        for (&self.entries) |*e| {
            if (!e.active or e.proto != proto or e.ext_port != dst_port) continue;
            if (!std.mem.eql(u8, &e.remote_ip, &remote_ip) or e.remote_port != remote_port) continue;
            if (sw.currentGeneration(e.vmid) != e.generation) {
                e.* = .{};
                return null;
            }
            e.last_used_tick = now_tick;

            const gw_mac = [6]u8{ 0x02, 0xCA, 0xFE, 0x00, 0x00, 0x01 };
            @memcpy(out_frame[0..frame.len], frame);
            @memcpy(out_frame[0..6], &e.int_mac);
            @memcpy(out_frame[6..12], &gw_mac);
            if (out_frame[14 + 8] > 1) out_frame[14 + 8] -= 1;
            @memcpy(out_frame[14 + 16 .. 14 + 20], &e.int_ip);
            std.mem.writeInt(u16, out_frame[14 + 10 .. 14 + 12], computeIpv4Checksum(out_frame[14 .. 14 + ihl]), .big);

            const out_l4 = out_frame[14 + ihl .. 14 + total_len];
            std.mem.writeInt(u16, out_l4[2..4], e.int_port, .big);
            const csum_off: usize = if (proto == 6) 16 else 6;
            const l4_csum = computeIpv4TransportChecksum(remote_ip, e.int_ip, proto, out_l4, csum_off);
            std.mem.writeInt(u16, out_l4[csum_off..][0..2], l4_csum, .big);

            return .{ .vmid = e.vmid, .len = frame.len };
        }
        return null;
    }
};

test "virtual_switch stateful NAT44 enforces default-deny, translates SNAT/DNAT, and revokes on detach" {
    var sw = Switch{};
    var nat = Nat44Table{};
    const vm_mac = [6]u8{ 0x02, 0xCA, 0x00, 0x00, 0x00, 0x09 };
    const vm_ip = [4]u8{ 10, 77, 0, 9 };
    const ext_mac = [6]u8{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 };
    const ext_ip = [4]u8{ 10, 0, 2, 15 };
    const gw_mac = [6]u8{ 0x52, 0x55, 0x0A, 0x00, 0x02, 0x02 };
    const remote_ip = [4]u8{ 1, 1, 1, 1 };

    var cfg = PortConfig{ .id = 9, .segment = 1, .mac = vm_mac, .ipv4_count = 1 };
    cfg.ipv4_addresses[0] = vm_ip;
    const gen = sw.attach(cfg) orelse return error.TestUnexpectedResult;

    // Build guest UDP frame to 1.1.1.1:5353
    var egress_in: [14 + 20 + 8 + 4]u8 = @splat(0);
    @memcpy(egress_in[0..6], &[_]u8{ 0x02, 0xCA, 0xFE, 0x00, 0x00, 0x01 });
    @memcpy(egress_in[6..12], &vm_mac);
    std.mem.writeInt(u16, egress_in[12..14], 0x0800, .big);
    egress_in[14] = 0x45;
    std.mem.writeInt(u16, egress_in[16..18], 20 + 8 + 4, .big);
    egress_in[22] = 64; // TTL
    egress_in[23] = 17; // UDP
    @memcpy(egress_in[26..30], &vm_ip);
    @memcpy(egress_in[30..34], &remote_ip);
    std.mem.writeInt(u16, egress_in[34..36], 12345, .big);
    std.mem.writeInt(u16, egress_in[36..38], 5353, .big);
    std.mem.writeInt(u16, egress_in[38..40], 12, .big);
    @memcpy(egress_in[42..46], "PING");

    var nat_out: [128]u8 = undefined;
    // Default-deny: must reject before explicit egress rule exists
    try std.testing.expectEqual(@as(?usize, null), nat.translateEgress(&sw, 9, gen, ext_mac, ext_ip, gw_mac, &egress_in, &nat_out, 1));

    // Allow egress UDP to 1.1.1.1:5353
    var remote_wide: [16]u8 = @splat(0);
    @memcpy(remote_wide[0..4], &remote_ip);
    _ = try sw.addRule(9, gen, sw.policyRevision(9, gen).?, .egress, .{
        .ip_version = .ipv4,
        .protocol = 17,
        .destination = remote_wide,
        .destination_port_first = 5353,
        .destination_port_last = 5353,
    });

    const snat_len = nat.translateEgress(&sw, 9, gen, ext_mac, ext_ip, gw_mac, &egress_in, &nat_out, 10) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(egress_in.len, snat_len);
    try std.testing.expectEqualSlices(u8, &ext_ip, nat_out[26..30]);
    try std.testing.expectEqual(@as(u8, 63), nat_out[22]); // TTL decremented
    const mapped_port = std.mem.readInt(u16, nat_out[34..36], .big);
    try std.testing.expect(mapped_port >= 40000);

    // Build external reply from 1.1.1.1:5353 -> 10.0.2.15:mapped_port
    var reply_in: [14 + 20 + 8 + 4]u8 = @splat(0);
    @memcpy(reply_in[0..6], &ext_mac);
    @memcpy(reply_in[6..12], &gw_mac);
    std.mem.writeInt(u16, reply_in[12..14], 0x0800, .big);
    reply_in[14] = 0x45;
    std.mem.writeInt(u16, reply_in[16..18], 20 + 8 + 4, .big);
    reply_in[22] = 55;
    reply_in[23] = 17;
    @memcpy(reply_in[26..30], &remote_ip);
    @memcpy(reply_in[30..34], &ext_ip);
    std.mem.writeInt(u16, reply_in[34..36], 5353, .big);
    std.mem.writeInt(u16, reply_in[36..38], mapped_port, .big);
    std.mem.writeInt(u16, reply_in[38..40], 12, .big);
    @memcpy(reply_in[42..46], "PONG");

    var dnat_out: [128]u8 = undefined;
    const dnat = nat.translateIngress(&sw, ext_ip, &reply_in, &dnat_out, 20) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(PortId, 9), dnat.vmid);
    try std.testing.expectEqualSlices(u8, &vm_mac, dnat_out[0..6]);
    try std.testing.expectEqualSlices(u8, &vm_ip, dnat_out[30..34]);
    try std.testing.expectEqual(@as(u16, 12345), std.mem.readInt(u16, dnat_out[36..38], .big));
    try std.testing.expectEqualStrings("PONG", dnat_out[42..46]);

    // Detach VM -> stale generation invalidates NAT44 flow automatically
    try std.testing.expect(sw.detach(9, gen));
    try std.testing.expectEqual(@as(?Nat44IngressResult, null), nat.translateIngress(&sw, ext_ip, &reply_in, &dnat_out, 30));
    try std.testing.expectEqual(@as(usize, 0), nat.activeCount());
}

test "virtual_switch: gateway ARP responder replies for gateway IP and ignores non-gateway" {
    var sw = Switch{};
    const vm_mac = [6]u8{ 0x02, 0xCA, 0x00, 0x00, 0x00, 0x05 };
    const vm_ip = [4]u8{ 10, 88, 0, 5 };
    const gen = sw.attach(.{
        .id = 5,
        .segment = 1,
        .mac = vm_mac,
        .ipv4_addresses = .{ vm_ip, @splat(0), @splat(0), @splat(0) },
        .ipv4_count = 1,
    }).?;

    var out: [128]u8 = undefined;
    var arp_req: [42]u8 = @splat(0);
    @memset(arp_req[0..6], 0xFF);
    @memcpy(arp_req[6..12], &vm_mac);
    std.mem.writeInt(u16, arp_req[12..14], 0x0806, .big);
    std.mem.writeInt(u16, arp_req[14..16], 1, .big);
    std.mem.writeInt(u16, arp_req[16..18], 0x0800, .big);
    arp_req[18] = 6;
    arp_req[19] = 4;
    std.mem.writeInt(u16, arp_req[20..22], 1, .big);
    @memcpy(arp_req[22..28], &vm_mac);
    @memcpy(arp_req[28..32], &vm_ip);
    @memcpy(arp_req[38..42], &[4]u8{ 10, 88, 0, 1 });

    const arp_len = sw.tryBuildGatewayArpReply(5, gen, &arp_req, &out) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 42), arp_len);
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, out[20..22], .big));
    try std.testing.expectEqualSlices(u8, &Switch.GATEWAY_MAC, out[22..28]);

    @memcpy(arp_req[38..42], &[4]u8{ 10, 88, 0, 6 });
    try std.testing.expectEqual(@as(?usize, null), sw.tryBuildGatewayArpReply(5, gen, &arp_req, &out));
}

test "virtual_switch: gateway IPv6 NDP NA responder answers solicitations for GATEWAY_LINK_LOCAL" {
    var sw = Switch{};
    const vm_mac = [6]u8{ 0x02, 0xCA, 0x00, 0x00, 0x00, 0x05 };
    const vm_ip6 = [16]u8{ 0xFD, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 5 };
    const gen = sw.attach(.{
        .id = 5,
        .segment = 1,
        .mac = vm_mac,
        .ipv6_addresses = .{ vm_ip6, @splat(0), @splat(0), @splat(0) },
        .ipv6_count = 1,
    }).?;

    var out: [128]u8 = undefined;
    var ns: [14 + 40 + 24]u8 = @splat(0);
    @memcpy(ns[0..6], &Switch.GATEWAY_MAC);
    @memcpy(ns[6..12], &vm_mac);
    std.mem.writeInt(u16, ns[12..14], 0x86DD, .big);
    ns[14] = 0x60;
    std.mem.writeInt(u16, ns[18..20], 24, .big);
    ns[20] = 58;
    ns[21] = 255;
    @memcpy(ns[22..38], &vm_ip6);
    @memcpy(ns[38..54], &Switch.GATEWAY_LINK_LOCAL);
    ns[54] = 135;
    @memcpy(ns[62..78], &Switch.GATEWAY_LINK_LOCAL);

    const na_len = sw.tryBuildGatewayNdpNaReply(5, gen, &ns, &out) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 86), na_len);
    try std.testing.expectEqual(@as(u8, 136), out[54]);
    try std.testing.expectEqualSlices(u8, &Switch.GATEWAY_MAC, out[80..86]);
}
