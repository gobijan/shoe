#import "app.h"

#include <ctype.h>
#include <glob.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>

#include <sys/stat.h>

#include <tllist.h>

#define LOG_MODULE "connections"
#define LOG_ENABLE_DBG 0
#include "log.h"
#include "debug.h"
#include "render.h"
#include "session.h"
#include "session-protocol.h"
#include "terminal.h"
#include "xmalloc.h"

/*
 * Shell > Connections: the other machines, for sessions there (over
 * SSH; macos/session.h). Those added there (or that windows were opened
 * on, with Other…), ~/.ssh/config's, those discovered from a running
 * Tailscale daemon (in the Connections panel only), and those footd
 * has sessions on; with how footd's connections to them are, as they
 * change (sessions_watch_remotes(), while it's open). A name given
 * there is shown instead of the address: in the menus, and the windows'
 * titles; with a badge, a dot in the machine's color (given there, or
 * else picked by its address).
 */

/* Those in the list: {Address, Name, Color (optional)}, in the user defaults */
static NSString *const servers_key = @"Servers";

/* Before, the machines used last (up to 8): the list, now */
static NSString *const recent_hosts_key = @"RecentHosts";

/*
 * The badges' colors. Emoji: the titles have them, and they're in color
 * wherever titles are (tabs, the Window menu, Mission Control…).
 */
static const struct {
    const char *key;    /* Color, in the list */
    const char *name;
    const char *emoji;
} badge_colors[] = {
    {"red", "Red", "🔴"},  /* Never picked: e.g. for production machines */
    {"orange", "Orange", "🟠"},
    {"yellow", "Yellow", "🟡"},
    {"green", "Green", "🟢"},
    {"blue", "Blue", "🔵"},
    {"purple", "Purple", "🟣"},
    {"brown", "Brown", "🟤"},
};

#define BADGE_COLORS (sizeof(badge_colors) / sizeof(badge_colors[0]))

@interface FootSSHHost : NSObject
@property (nonatomic, copy) NSString *address;
@property (nonatomic, copy) NSString *hostname;
@property (nonatomic) BOOL hostnameSet;
@property (nonatomic, copy) NSString *user;
@property (nonatomic) BOOL userSet;
@property (nonatomic, copy) NSString *port;
@property (nonatomic) BOOL portSet;
@property (nonatomic, copy) NSString *proxyJump;
@property (nonatomic) BOOL proxyJumpSet;
@end

@implementation FootSSHHost
@end

@interface FootSSHRule : NSObject
@property (nonatomic, copy) NSArray<NSString *> *patterns;
@property (nonatomic, copy) NSString *key;
@property (nonatomic, copy) NSString *value;
@end

@implementation FootSSHRule
@end

@interface FootTailscalePeer : NSObject
@property (nonatomic, copy) NSString *address;      /* MagicDNS FQDN or IP */
@property (nonatomic, copy) NSString *shortName;    /* Short label for display */
@property (nonatomic, copy) NSString *dnsName;      /* MagicDNS FQDN without trailing dot */
@property (nonatomic, copy) NSArray<NSString *> *ips;
@property (nonatomic, copy) NSString *os;
@property (nonatomic) BOOL online;
@end

@implementation FootTailscalePeer
@end

@interface FootServer : NSObject
@property (nonatomic, copy) NSString *address;  /* As for ssh: [user@]host, or a Host of ~/.ssh/config */
@property (nonatomic, copy) NSString *name;     /* nil: none */
@property (nonatomic, copy) NSString *color;    /* Its key; nil: picked by the address */
@property (nonatomic) BOOL saved;               /* In the list */
@property (nonatomic) BOOL ssh_config;          /* A Host of ~/.ssh/config */
@property (nonatomic) BOOL active_session;      /* Has sessions or non-idle remote state */
@property (nonatomic, copy) NSString *sshHostname;
@property (nonatomic, copy) NSString *sshUser;
@property (nonatomic, copy) NSString *sshPort;
@property (nonatomic, copy) NSString *sshProxyJump;
@property (nonatomic) BOOL tailscale;
@property (nonatomic, copy) NSString *tailscaleDisplayName;
@property (nonatomic, copy) NSString *tailscaleDNS;
@property (nonatomic, copy) NSString *tailscaleIP;
@property (nonatomic, copy) NSString *tailscaleOS;
@property (nonatomic) BOOL tailscaleOnline;
@property (nonatomic, readonly) NSString *title;  /* Its name, Tailscale short name, or address */
@end

@implementation FootServer
- (NSString *)title
{
    if (self.name != nil)
        return self.name;
    if (self.tailscaleDisplayName != nil)
        return self.tailscaleDisplayName;
    return self.address;
}
@end

/* What footd says about a machine (REMOTES) */
@interface FootServerStatus : NSObject
@property (nonatomic) enum session_remote_state state;
@property (nonatomic) uint32_t sessions;
@property (nonatomic, copy) NSString *detail;   /* nil: none */

/* Its ports that are open on this Mac (ports.h), and what they are here */
@property (nonatomic, copy) NSArray<NSNumber *> *ports;
@property (nonatomic, copy) NSArray<NSNumber *> *local_ports;
@end

@implementation FootServerStatus
@end

/*
 * OpenSSH config line tokenizer: handles optional '=', spaces around '=',
 * quoted values (preserving internal spaces), and unquoted '#' comments.
 */
static BOOL
ssh_parse_line(const char *line, NSString **outKey, NSArray<NSString *> **outValues)
{
    const char *p = line;
    while (*p == ' ' || *p == '\t')
        p++;
    if (*p == '\0' || *p == '\r' || *p == '\n' || *p == '#')
        return NO;

    const char *keyStart = p;
    while (*p != '\0' && *p != ' ' && *p != '\t' && *p != '=' && *p != '\r' && *p != '\n')
        p++;
    if (p == keyStart)
        return NO;

    NSString *key = [[NSString alloc] initWithBytes:keyStart
                                             length:(NSUInteger)(p - keyStart)
                                           encoding:NSUTF8StringEncoding];
    if (key == nil)
        return NO;

    while (*p == ' ' || *p == '\t')
        p++;
    if (*p == '=') {
        p++;
        while (*p == ' ' || *p == '\t')
            p++;
    }

    NSMutableArray<NSString *> *values = [NSMutableArray array];
    while (*p != '\0' && *p != '\r' && *p != '\n') {
        while (*p == ' ' || *p == '\t')
            p++;
        if (*p == '\0' || *p == '\r' || *p == '\n' || *p == '#')
            break;

        NSMutableData *buf = [NSMutableData data];
        BOOL inQuotes = NO;
        while (*p != '\0' && *p != '\r' && *p != '\n') {
            if (*p == '"') {
                inQuotes = !inQuotes;
                p++;
                continue;
            }
            if (!inQuotes && (*p == ' ' || *p == '\t'))
                break;
            [buf appendBytes:p length:1];
            p++;
        }

        NSString *tok = [[NSString alloc] initWithData:buf encoding:NSUTF8StringEncoding];
        if (tok != nil && tok.length > 0)
            [values addObject:tok];
    }

    if (values.count == 0)
        return NO;

    *outKey = key;
    *outValues = values;
    return YES;
}

/* Exact OpenSSH Host pattern matcher: only '*' and '?' are wildcards. */
static bool
ssh_match_glob(const char *pat, const char *str)
{
    const char *star_p = NULL;
    const char *star_s = NULL;

    while (*str != '\0') {
        if (*pat == '*') {
            star_p = pat++;
            star_s = str;
        } else if (*pat == '?' || *pat == *str) {
            pat++;
            str++;
        } else if (star_p != NULL) {
            pat = star_p + 1;
            str = ++star_s;
        } else {
            return false;
        }
    }
    while (*pat == '*')
        pat++;
    return *pat == '\0';
}

static bool
ssh_patterns_match(NSArray<NSString *> *patterns, NSString *alias)
{
    const char *name = alias.UTF8String;
    if (name == NULL || patterns == nil)
        return false;

    bool matched = false;
    for (NSString *pat in patterns) {
        const char *p = pat.UTF8String;
        if (p == NULL || p[0] == '\0')
            continue;
        if (p[0] == '!') {
            if (p[1] != '\0' && ssh_match_glob(p + 1, name))
                return false;
        } else {
            if (ssh_match_glob(p, name))
                matched = true;
        }
    }
    return matched;
}

/* Expands %h -> alias and %% -> %. Returns nil if any unsupported % token appears. */
static NSString *
ssh_expand_hostname(NSString *raw, NSString *alias)
{
    if (raw == nil || raw.length == 0)
        return nil;

    const char *s = raw.UTF8String;
    if (s == NULL)
        return nil;

    NSMutableString *out = [NSMutableString string];
    for (const char *p = s; *p != '\0'; p++) {
        if (*p != '%') {
            const char *start = p;
            while (p[1] != '\0' && p[1] != '%')
                p++;
            NSString *seg = [[NSString alloc] initWithBytes:start
                                                     length:(NSUInteger)(p - start + 1)
                                                   encoding:NSUTF8StringEncoding];
            if (seg != nil)
                [out appendString:seg];
            continue;
        }
        p++;
        if (*p == 'h')
            [out appendString:alias];
        else if (*p == '%')
            [out appendString:@"%"];
        else
            return nil;
    }
    return out.length > 0 ? out : nil;
}

static NSString *
ssh_valid_nondefault_port(NSString *raw)
{
    if (raw == nil || raw.length == 0)
        return nil;
    const char *s = raw.UTF8String;
    if (s == NULL || s[0] < '0' || s[0] > '9')
        return nil;
    char *end = NULL;
    const unsigned long port = strtoul(s, &end, 10);
    if (end == s || *end != '\0' || port == 0 || port > 65535 || port == 22)
        return nil;
    return [NSString stringWithFormat:@"%lu", port];
}

static void
ssh_config_parse_file(const char *path, const char *home,
                      NSMutableOrderedSet<NSString *> *order,
                      NSMutableDictionary<NSString *, FootSSHHost *> *hosts,
                      NSMutableArray<FootSSHRule *> *rules,
                      NSArray<NSString *> *__autoreleasing *activePatterns,
                      int depth)
{
    if (depth >= 8)
        return;

    FILE *f = fopen(path, "r");
    if (f == NULL)
        return;

    char *line = NULL;
    size_t size = 0;

    while (getline(&line, &size, f) > 0) {
        NSString *key = nil;
        NSArray<NSString *> *values = nil;
        if (!ssh_parse_line(line, &key, &values))
            continue;

        if ([key caseInsensitiveCompare:@"Host"] == NSOrderedSame) {
            *activePatterns = values;
            for (NSString *word in values) {
                if (word.length == 0 || [word hasPrefix:@"-"])
                    continue;
                /* Patterns aren't concrete machines */
                if ([word rangeOfCharacterFromSet:
                        [NSCharacterSet characterSetWithCharactersInString:@"*?!"]].location != NSNotFound)
                {
                    continue;
                }
                if (hosts[word] == nil) {
                    FootSSHHost *h = [[FootSSHHost alloc] init];
                    h.address = word;
                    hosts[word] = h;
                    [order addObject:word];
                }
            }
            continue;
        }

        if ([key caseInsensitiveCompare:@"Match"] == NSOrderedSame) {
            if (values.count == 1 && [values[0] caseInsensitiveCompare:@"all"] == NSOrderedSame)
                *activePatterns = @[@"*"];
            else
                *activePatterns = nil;
            continue;
        }

        if ([key caseInsensitiveCompare:@"Include"] == NSOrderedSame) {
            NSArray<NSString *> *savedPatterns = *activePatterns;
            for (NSString *word in values) {
                const char *w = word.UTF8String;
                if (w == NULL || w[0] == '\0')
                    continue;

                char *pattern = NULL;
                if (w[0] == '~' && (w[1] == '/' || w[1] == '\0') && home != NULL)
                    pattern = xasprintf("%s%s", home, w + 1);
                else if (w[0] != '/' && home != NULL)
                    pattern = xasprintf("%s/.ssh/%s", home, w);
                else
                    pattern = xstrdup(w);

                glob_t g;
                if (glob(pattern, 0, NULL, &g) == 0) {
                    for (size_t i = 0; i < g.gl_pathc; i++) {
                        struct stat st;
                        if (stat(g.gl_pathv[i], &st) == 0 && S_ISREG(st.st_mode)) {
                            ssh_config_parse_file(g.gl_pathv[i], home, order, hosts, rules,
                                                  activePatterns, depth + 1);
                        }
                    }
                    globfree(&g);
                }
                free(pattern);
                *activePatterns = savedPatterns;
            }
            continue;
        }

        if (*activePatterns == nil)
            continue;

        if ([key caseInsensitiveCompare:@"HostName"] == NSOrderedSame ||
            [key caseInsensitiveCompare:@"User"] == NSOrderedSame ||
            [key caseInsensitiveCompare:@"Port"] == NSOrderedSame ||
            [key caseInsensitiveCompare:@"ProxyJump"] == NSOrderedSame)
        {
            FootSSHRule *rule = [[FootSSHRule alloc] init];
            rule.patterns = *activePatterns;
            rule.key = key.lowercaseString;
            rule.value = values[0];
            [rules addObject:rule];
        }
    }

    free(line);
    fclose(f);
}

/*
 * ~/.ssh/config's hosts (and its includes'): concrete aliases with first-match-wins
 * display metadata (HostName, User, Port, ProxyJump).
 */
static NSArray<FootSSHHost *> *
ssh_config_load_path(const char *path, const char *home)
{
    NSMutableOrderedSet<NSString *> *order = [NSMutableOrderedSet orderedSet];
    NSMutableDictionary<NSString *, FootSSHHost *> *hosts = [NSMutableDictionary dictionary];
    NSMutableArray<FootSSHRule *> *rules = [NSMutableArray array];
    /* OpenSSH directives before the first Host apply to all hosts and win first */
    NSArray<NSString *> *activePatterns = @[@"*"];

    ssh_config_parse_file(path, home, order, hosts, rules, &activePatterns, 0);

    for (FootSSHRule *rule in rules) {
        const BOOL isHostname = [rule.key isEqualToString:@"hostname"];
        const BOOL isUser = [rule.key isEqualToString:@"user"];
        const BOOL isPort = [rule.key isEqualToString:@"port"];
        const BOOL isJump = [rule.key isEqualToString:@"proxyjump"];

        for (NSString *alias in order) {
            if (!ssh_patterns_match(rule.patterns, alias))
                continue;
            FootSSHHost *h = hosts[alias];
            if (isHostname && !h.hostnameSet) {
                h.hostname = ssh_expand_hostname(rule.value, alias);
                h.hostnameSet = YES;
            } else if (isUser && !h.userSet) {
                h.user = rule.value;
                h.userSet = YES;
            } else if (isPort && !h.portSet) {
                h.port = ssh_valid_nondefault_port(rule.value);
                h.portSet = YES;
            } else if (isJump && !h.proxyJumpSet) {
                if ([rule.value caseInsensitiveCompare:@"none"] != NSOrderedSame)
                    h.proxyJump = rule.value;
                h.proxyJumpSet = YES;
            }
        }
    }

    NSMutableArray<FootSSHHost *> *result = [NSMutableArray arrayWithCapacity:order.count];
    for (NSString *alias in order)
        [result addObject:hosts[alias]];
    return result;
}

static NSArray<FootSSHHost *> *
ssh_config_entries(void)
{
    const char *home = getenv("HOME");
    if (home == NULL)
        return @[];
    char *path = xasprintf("%s/.ssh/config", home);
    NSArray<FootSSHHost *> *entries = ssh_config_load_path(path, home);
    free(path);
    return entries;
}

static NSArray<NSString *> *
ssh_hosts(void)
{
    return [ssh_config_entries() valueForKey:@"address"];
}

/*
 * Tailscale peer discovery (non-blocking, on-demand only: no idle polling)
 */

static NSString *
tailscale_pretty_os(NSString *raw)
{
    if (raw == nil || raw.length == 0)
        return nil;
    if ([raw caseInsensitiveCompare:@"linux"] == NSOrderedSame)
        return @"Linux";
    if ([raw caseInsensitiveCompare:@"macos"] == NSOrderedSame)
        return @"macOS";
    if ([raw caseInsensitiveCompare:@"windows"] == NSOrderedSame)
        return @"Windows";
    if ([raw caseInsensitiveCompare:@"freebsd"] == NSOrderedSame)
        return @"FreeBSD";
    return raw;
}

static NSArray<FootTailscalePeer *> *
parse_tailscale_status(NSData *json)
{
    if (json == nil || json.length == 0)
        return nil;

    id root = [NSJSONSerialization JSONObjectWithData:json options:0 error:nil];
    if (![root isKindOfClass:[NSDictionary class]])
        return nil;

    NSString *state = root[@"BackendState"];
    if (![state isKindOfClass:[NSString class]] || ![state isEqualToString:@"Running"])
        return @[];

    NSDictionary *peersDict = root[@"Peer"];
    if (![peersDict isKindOfClass:[NSDictionary class]])
        return @[];

    NSMutableArray<FootTailscalePeer *> *peers = [NSMutableArray array];
    for (id value in peersDict.allValues) {
        if (![value isKindOfClass:[NSDictionary class]])
            continue;
        NSDictionary *peer = value;

        id expired = peer[@"Expired"];
        if ([expired respondsToSelector:@selector(boolValue)] && [expired boolValue])
            continue;

        id osRaw = peer[@"OS"];
        NSString *os = [osRaw isKindOfClass:[NSString class]] ? osRaw : nil;
        if (os != nil &&
            ([os caseInsensitiveCompare:@"iOS"] == NSOrderedSame ||
             [os caseInsensitiveCompare:@"android"] == NSOrderedSame ||
             [os caseInsensitiveCompare:@"tvOS"] == NSOrderedSame))
        {
            continue;
        }

        id exitOpt = peer[@"ExitNodeOption"];
        if ([exitOpt respondsToSelector:@selector(boolValue)] && [exitOpt boolValue] &&
            [peer[@"Location"] isKindOfClass:[NSDictionary class]])
        {
            continue;
        }

        id dnsRaw = peer[@"DNSName"];
        NSString *dns = [dnsRaw isKindOfClass:[NSString class]]
            ? [dnsRaw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]
            : nil;
        while (dns != nil && [dns hasSuffix:@"."])
            dns = [dns substringToIndex:dns.length - 1];
        if (dns.length == 0)
            dns = nil;

        id hostRaw = peer[@"HostName"];
        NSString *hostName = [hostRaw isKindOfClass:[NSString class]]
            ? [hostRaw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]
            : nil;
        if (hostName.length == 0)
            hostName = nil;

        NSMutableArray<NSString *> *ips = [NSMutableArray array];
        id ipsRaw = peer[@"TailscaleIPs"];
        if ([ipsRaw isKindOfClass:[NSArray class]]) {
            for (id ipObj in ipsRaw) {
                if ([ipObj isKindOfClass:[NSString class]]) {
                    NSString *ipStr = [ipObj stringByTrimmingCharactersInSet:
                        NSCharacterSet.whitespaceAndNewlineCharacterSet];
                    if (ipStr.length > 0)
                        [ips addObject:ipStr];
                }
            }
        }

        NSString *preferredIP = nil;
        for (NSString *ip in ips) {
            if ([ip rangeOfString:@":"].location == NSNotFound) {
                preferredIP = ip;
                break;
            }
        }
        if (preferredIP == nil && ips.count > 0)
            preferredIP = ips[0];

        NSString *address = dns != nil ? dns : preferredIP;
        if (address == nil || address.length == 0)
            continue;

        NSString *shortName = nil;
        if (dns != nil) {
            const NSRange dot = [dns rangeOfString:@"."];
            shortName = dot.location != NSNotFound ? [dns substringToIndex:dot.location] : dns;
        } else if (hostName != nil) {
            shortName = hostName;
        } else {
            shortName = address;
        }

        FootTailscalePeer *entry = [[FootTailscalePeer alloc] init];
        entry.address = address;
        entry.shortName = shortName;
        entry.dnsName = dns;
        entry.ips = ips;
        entry.os = tailscale_pretty_os(os);
        id online = peer[@"Online"];
        entry.online = [online respondsToSelector:@selector(boolValue)] && [online boolValue];
        [peers addObject:entry];
    }

    return peers;
}

static NSString *
tailscale_executable(void)
{
    const char *override = getenv("SHOE_TAILSCALE");
    if (override != NULL) {
        if (override[0] == '\0' || strcasecmp(override, "none") == 0)
            return nil;
        return access(override, X_OK) == 0 ? [NSString stringWithUTF8String:override] : nil;
    }

    static const char *const candidates[] = {
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/opt/homebrew/bin/tailscale",
        "/usr/local/bin/tailscale",
    };
    for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
        if (access(candidates[i], X_OK) == 0)
            return [NSString stringWithUTF8String:candidates[i]];
    }

    const char *pathEnv = getenv("PATH");
    if (pathEnv == NULL)
        return nil;

    char *copy = xstrdup(pathEnv);
    char *p = copy;
    NSString *found = nil;
    for (char *dir; (dir = strsep(&p, ":")) != NULL;) {
        if (dir[0] == '\0')
            continue;
        char *candidate = xasprintf("%s/tailscale", dir);
        if (access(candidate, X_OK) == 0) {
            found = [NSString stringWithUTF8String:candidate];
            free(candidate);
            break;
        }
        free(candidate);
    }
    free(copy);
    return found;
}

static NSString *
host_part(NSString *address)
{
    if (address == nil)
        return nil;
    const NSRange at = [address rangeOfString:@"@" options:NSBackwardsSearch];
    return at.location != NSNotFound ? [address substringFromIndex:NSMaxRange(at)] : address;
}

static BOOL
server_matches_peer(FootServer *server, FootTailscalePeer *peer, BOOL useShortName)
{
    /* Match only the effective connection target so an alias never shadows another host */
    NSString *target = server.sshHostname != nil ? server.sshHostname : host_part(server.address);
    if (target == nil || target.length == 0)
        return NO;

    NSMutableArray<NSString *> *peerKeys = [NSMutableArray array];
    if (peer.dnsName != nil)
        [peerKeys addObject:peer.dnsName];
    if (useShortName && peer.shortName != nil)
        [peerKeys addObject:peer.shortName];
    if (peer.ips != nil)
        [peerKeys addObjectsFromArray:peer.ips];

    for (NSString *key in peerKeys) {
        if ([target caseInsensitiveCompare:key] == NSOrderedSame)
            return YES;
    }
    return NO;
}

static void
merge_tailscale_peers(NSMutableDictionary<NSString *, FootServer *> *by_address,
                      NSArray<FootTailscalePeer *> *peers)
{
    if (peers.count == 0)
        return;

    /* Only match on shortName when it is unique across all peers */
    NSCountedSet<NSString *> *shortCounts = [NSCountedSet set];
    for (FootTailscalePeer *peer in peers) {
        if (peer.shortName != nil)
            [shortCounts addObject:peer.shortName.lowercaseString];
    }

    NSArray<FootServer *> *existing = by_address.allValues;
    for (FootTailscalePeer *peer in peers) {
        const BOOL uniqueShort = peer.shortName != nil &&
            [shortCounts countForObject:peer.shortName.lowercaseString] == 1;
        BOOL matched = NO;
        NSString *preferredIP = nil;
        for (NSString *ip in peer.ips) {
            if ([ip rangeOfString:@":"].location == NSNotFound) {
                preferredIP = ip;
                break;
            }
        }
        if (preferredIP == nil && peer.ips.count > 0)
            preferredIP = peer.ips[0];

        for (FootServer *server in existing) {
            if (server_matches_peer(server, peer, uniqueShort)) {
                server.tailscale = YES;
                server.tailscaleOnline = peer.online;
                server.tailscaleOS = peer.os;
                server.tailscaleDNS = peer.dnsName;
                server.tailscaleIP = preferredIP;
                if (!server.ssh_config && server.name == nil)
                    server.tailscaleDisplayName = peer.shortName;
                matched = YES;
            }
        }

        if (!matched && by_address[peer.address] == nil) {
            FootServer *server = [[FootServer alloc] init];
            server.address = peer.address;
            server.tailscale = YES;
            server.tailscaleDisplayName = peer.shortName;
            server.tailscaleOnline = peer.online;
            server.tailscaleOS = peer.os;
            server.tailscaleDNS = peer.dnsName;
            server.tailscaleIP = preferredIP;
            by_address[peer.address] = server;
        }
    }
}

#define TAILSCALE_MAX_JSON (8 * 1024 * 1024)
#define TAILSCALE_CACHE_TTL 15.0

/*
 * The list
 */

static NSArray<NSDictionary *> *
saved_servers(void)
{
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;

    if ([defaults objectForKey:servers_key] == nil) {
        NSMutableArray *servers = [NSMutableArray array];
        for (id host in [defaults arrayForKey:recent_hosts_key]) {
            if ([host isKindOfClass:[NSString class]])
                [servers addObject:@{@"Address": host}];
        }
        [defaults setObject:servers forKey:servers_key];
        [defaults removeObjectForKey:recent_hosts_key];
    }

    NSMutableArray *servers = [NSMutableArray array];
    for (id server in [defaults arrayForKey:servers_key]) {
        if ([server isKindOfClass:[NSDictionary class]] &&
            [server[@"Address"] isKindOfClass:[NSString class]])
        {
            [servers addObject:server];
        }
    }
    return servers;
}

/* The list's entries, by address (while the list doesn't change) */
static NSDictionary<NSString *, NSDictionary *> *saved_by_address;

static void
save_servers(NSArray<NSDictionary *> *servers)
{
    [NSUserDefaults.standardUserDefaults setObject:servers forKey:servers_key];
    saved_by_address = nil;

    /* The windows' titles have the names, and colors */
    tll_foreach(app_wayland()->terms, it) {
        if (session_link_host(it->item->session) != NULL)
            render_refresh_title(it->item);
    }
}

static NSDictionary *
saved_server(NSString *address)
{
    if (address == nil)
        return nil;

    if (saved_by_address == nil) {
        NSMutableDictionary *all = [NSMutableDictionary dictionary];
        for (NSDictionary *server in saved_servers())
            all[server[@"Address"]] = server;
        saved_by_address = all;
    }
    return saved_by_address[address];
}

/* A string of the list's entry (nil: none) */
static NSString *
saved_string(NSString *address, NSString *key)
{
    NSString *value = saved_server(address)[key];
    return [value isKindOfClass:[NSString class]] && value.length > 0 ? value : nil;
}

NSString *
connections_name(NSString *address)
{
    return saved_string(address, @"Name");
}

NSString *
connections_title(NSString *address)
{
    NSString *name = connections_name(address);
    return name != nil ? name : address;
}

/* Picked by the address: always the same one (FNV-1a), not red */
static size_t
picked_color(NSString *address)
{
    uint32_t hash = 2166136261u;
    for (const char *p = address.UTF8String; p != NULL && *p != '\0'; p++)
        hash = (hash ^ (uint8_t)*p) * 16777619u;
    return 1 + hash % (BADGE_COLORS - 1);
}

/* 'key''s (nil, or unknown: picked by the address) */
static size_t
badge_color(NSString *address, NSString *key)
{
    for (size_t i = 0; key != nil && i < BADGE_COLORS; i++) {
        if (strcmp(key.UTF8String, badge_colors[i].key) == 0)
            return i;
    }
    return picked_color(address);
}

NSString *
connections_badge(NSString *address)
{
    if (address == nil)
        return nil;

    /* Its name, or else its host (without the user) */
    NSString *what = connections_name(address);
    if (what == nil) {
        const NSRange at = [address rangeOfString:@"@" options:NSBackwardsSearch];
        what = at.location != NSNotFound ? [address substringFromIndex:NSMaxRange(at)] : address;
    }

    const size_t color = badge_color(address, saved_string(address, @"Color"));
    return [NSString stringWithFormat:@"%@ %@", @(badge_colors[color].emoji), what];
}

/* The list, and the address's entry in it (or NSNotFound) */
static NSMutableArray<NSDictionary *> *
servers_with(NSString *address, NSUInteger *index)
{
    NSMutableArray *servers = [saved_servers() mutableCopy];
    *index = [servers indexOfObjectPassingTest:^BOOL(NSDictionary *server, NSUInteger i, BOOL *stop) {
        return [server[@"Address"] isEqualToString:address];
    }];
    return servers;
}

void
connections_remember(NSString *address)
{
    NSUInteger index;
    NSMutableArray *servers = servers_with(address, &index);
    if (index != NSNotFound || [ssh_hosts() containsObject:address])
        return;

    [servers addObject:@{@"Address": address}];
    save_servers(servers);
}

/* 'old' (nil: none) is now 'address', called 'name', in 'color' (nil: none, picked) */
static void
save_server(NSString *old, NSString *address, NSString *name, NSString *color)
{
    NSUInteger index;
    NSMutableArray *servers = servers_with(old != nil ? old : address, &index);

    /* (Another one had that address: it's this one now) */
    NSIndexSet *others = [servers indexesOfObjectsPassingTest:^BOOL(NSDictionary *server, NSUInteger i, BOOL *stop) {
        return i != index && [server[@"Address"] isEqualToString:address];
    }];

    NSMutableDictionary *server = [NSMutableDictionary dictionaryWithObject:address forKey:@"Address"];
    if (name != nil)
        server[@"Name"] = name;
    if (color != nil)
        server[@"Color"] = color;
    if (index != NSNotFound)
        servers[index] = server;
    else
        [servers addObject:server];
    [servers removeObjectsAtIndexes:others];
    save_servers(servers);
}

static void
forget_server(NSString *address)
{
    NSUInteger index;
    NSMutableArray *servers = servers_with(address, &index);
    if (index == NSNotFound)
        return;

    [servers removeObjectAtIndex:index];
    save_servers(servers);
}

/* All of them, sorted: saved, ~/.ssh/config, active sessions, then Tailscale-only peers */
static NSArray<FootServer *> *
all_servers(NSDictionary<NSString *, FootServerStatus *> *status,
            NSArray<FootTailscalePeer *> *tailscalePeers)
{
    NSMutableDictionary<NSString *, FootServer *> *by_address = [NSMutableDictionary dictionary];
    FootServer *(^server_at)(NSString *) = ^FootServer *(NSString *address) {
        FootServer *server = by_address[address];
        if (server == nil) {
            server = [[FootServer alloc] init];
            server.address = address;
            by_address[address] = server;
        }
        return server;
    };

    for (NSDictionary *saved in saved_servers()) {
        FootServer *server = server_at(saved[@"Address"]);
        server.saved = YES;
        server.name = connections_name(server.address);
        server.color = saved_string(server.address, @"Color");
    }
    for (FootSSHHost *host in ssh_config_entries()) {
        FootServer *server = server_at(host.address);
        server.ssh_config = YES;
        server.sshHostname = host.hostname;
        server.sshUser = host.user;
        server.sshPort = host.port;
        server.sshProxyJump = host.proxyJump;
    }
    [status enumerateKeysAndObjectsUsingBlock:^(NSString *host, FootServerStatus *s, BOOL *stop) {
        if (s.sessions > 0 || s.state != SESSION_REMOTE_IDLE)
            server_at(host).active_session = YES;
    }];

    merge_tailscale_peers(by_address, tailscalePeers);

    return [by_address.allValues sortedArrayUsingComparator:^NSComparisonResult(FootServer *a, FootServer *b) {
        const BOOL aKnown = a.saved || a.ssh_config || a.active_session;
        const BOOL bKnown = b.saved || b.ssh_config || b.active_session;
        if (aKnown != bKnown)
            return aKnown ? NSOrderedAscending : NSOrderedDescending;
        if (!aKnown && a.tailscaleOnline != b.tailscaleOnline)
            return a.tailscaleOnline ? NSOrderedAscending : NSOrderedDescending;
        return [a.title localizedStandardCompare:b.title];
    }];
}

NSArray<NSString *> *
connections_addresses(void)
{
    /* Tailscale peers stay in Connections (⇧⌘K) so menus and Command Palette stay compact */
    return [all_servers(nil, nil) valueForKey:@"address"];
}

/* As for ssh, and not an option: [user@]host, or a Host of ~/.ssh/config (nil: it isn't) */
NSString *
connections_address(NSString *text)
{
    NSString *address = [text stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (address.length == 0 || [address hasPrefix:@"-"] ||
        [address rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location != NSNotFound)
    {
        return nil;
    }
    return address;
}

/*
 * The window
 */

@interface FootServerCell : NSTableCellView
@property (nonatomic) NSTextField *badge;       /* Its color (as in the titles) */
@property (nonatomic) NSTextField *title;
@property (nonatomic) NSTextField *subtitle;
@property (nonatomic) NSImageView *status_icon;
@property (nonatomic) NSTextField *status;
@end

static NSTextField *
label(CGFloat size, NSColor *color)
{
    NSTextField *label = [NSTextField labelWithString:@""];
    label.font = [NSFont systemFontOfSize:size];
    label.textColor = color;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    return label;
}

@implementation FootServerCell

- (instancetype)init
{
    self = [super initWithFrame:NSZeroRect];
    if (self == nil)
        return nil;

    _badge = label(NSFont.systemFontSize, NSColor.labelColor);
    _title = label(NSFont.systemFontSize, NSColor.labelColor);
    _subtitle = label(NSFont.smallSystemFontSize, NSColor.secondaryLabelColor);
    _status = label(NSFont.smallSystemFontSize, NSColor.secondaryLabelColor);
    _status.alignment = NSTextAlignmentRight;
    _status_icon = [[NSImageView alloc] init];
    _status_icon.translatesAutoresizingMaskIntoConstraints = NO;
    _status_icon.symbolConfiguration =
        [NSImageSymbolConfiguration configurationWithPointSize:NSFont.smallSystemFontSize
                                                        weight:NSFontWeightMedium];

    /* The status gives way first */
    [_badge setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                     forOrientation:NSLayoutConstraintOrientationHorizontal];
    [_title setContentCompressionResistancePriority:NSLayoutPriorityDefaultHigh
                                     forOrientation:NSLayoutConstraintOrientationHorizontal];
    [_status setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                      forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSStackView *text = [NSStackView stackViewWithViews:@[_title, _subtitle]];
    text.orientation = NSUserInterfaceLayoutOrientationVertical;
    text.alignment = NSLayoutAttributeLeading;
    text.spacing = 1;
    text.translatesAutoresizingMaskIntoConstraints = NO;

    for (NSView *view in @[_badge, text, _status_icon, _status])
        [self addSubview:view];
    self.textField = _title;

    [NSLayoutConstraint activateConstraints:@[
        [_badge.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:8],
        [_badge.firstBaselineAnchor constraintEqualToAnchor:_title.firstBaselineAnchor],
        [text.leadingAnchor constraintEqualToAnchor:_badge.trailingAnchor constant:6],
        [text.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_status_icon.leadingAnchor constraintGreaterThanOrEqualToAnchor:text.trailingAnchor constant:12],
        [_status_icon.centerYAnchor constraintEqualToAnchor:_status.centerYAnchor],
        [_status.leadingAnchor constraintEqualToAnchor:_status_icon.trailingAnchor constant:4],
        [_status.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-8],
        [_status.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
    ]];
    return self;
}

@end

/* What the status says, and its symbol (nil: none) in 'color' */
static NSString *
status_text(FootServerStatus *s, NSString **symbol, NSColor **color)
{
    *symbol = nil;
    *color = NSColor.secondaryLabelColor;
    if (s == nil)
        return @"";

    /* (ssh says what it is) */
    NSString *detail = [s.detail hasPrefix:@"ssh: "] ? [s.detail substringFromIndex:5] : s.detail;

    NSString *sessions = s.sessions == 1 ? @"1 session"
        : [NSString stringWithFormat:@"%u sessions", s.sessions];

    /* Its ports that are open here: "ports 3000, 5432 (here: 5433)" */
    NSMutableArray<NSString *> *ports = [NSMutableArray array];
    for (NSUInteger i = 0; i < s.ports.count; i++) {
        [ports addObject:[s.ports[i] isEqual:s.local_ports[i]]
            ? s.ports[i].stringValue
            : [NSString stringWithFormat:@"%@ (here: %@)", s.ports[i], s.local_ports[i]]];
    }
    NSString *open = ports.count == 0 ? @"" : [NSString stringWithFormat:@" · %@ %@",
        ports.count == 1 ? @"port" : @"ports", [ports componentsJoinedByString:@", "]];

    switch (s.state) {
    case SESSION_REMOTE_IDLE:
        if (s.sessions == 0)
            return @"";
        *symbol = @"pause.circle";
        return [NSString stringWithFormat:@"Not connected · %@", sessions];

    case SESSION_REMOTE_CONNECTING:
        *symbol = @"arrow.triangle.2.circlepath";
        return @"Connecting…";

    case SESSION_REMOTE_CONNECTED:
        *symbol = @"checkmark.circle.fill";
        *color = NSColor.systemGreenColor;
        return s.sessions > 0 ? [NSString stringWithFormat:@"Connected · %@%@", sessions, open]
                              : [@"Connected" stringByAppendingString:open];

    case SESSION_REMOTE_RETRYING:
        *symbol = @"exclamationmark.triangle.fill";
        *color = NSColor.systemOrangeColor;
        return detail != nil
            ? [NSString stringWithFormat:@"Can't connect, trying again: %@", detail]
            : @"Connecting again…";

    case SESSION_REMOTE_FAILED:
        *symbol = @"xmark.octagon.fill";
        *color = NSColor.systemRedColor;
        return detail != nil
            ? [NSString stringWithFormat:@"Can't connect: %@", detail] : @"Can't connect";

    case SESSION_REMOTE_ASKING:
        *symbol = @"questionmark.circle.fill";
        *color = NSColor.systemBlueColor;
        return @"shoed isn't installed: its window asks";

    case SESSION_REMOTE_INSTALLING:
        *symbol = @"arrow.down.circle";
        return @"Installing shoed…";

    case SESSION_REMOTE_REMOVING:
        *symbol = @"trash.circle";
        return @"Removing shoed…";

    case SESSION_REMOTE_LOGIN:
        *symbol = @"key.fill";
        *color = NSColor.systemBlueColor;
        return @"Logging in: its window asks";
    }
    return @"";
}

/* Its name, address and color, in an alert (adding one: 'server' nil) */
@interface FootServerEditor : NSObject
@property (nonatomic) NSAlert *alert;
@property (nonatomic) NSTextField *name;
@property (nonatomic) NSTextField *address;
@property (nonatomic) NSPopUpButton *color;   /* Its items' represented objects: the keys */
@property (nonatomic) NSButton *ok;
@end

@implementation FootServerEditor

- (instancetype)initWithServer:(FootServer *)server
{
    self = [super init];
    if (self == nil)
        return nil;

    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = server == nil ? @"Add a Server" : @"Edit Server";
    alert.informativeText = @"The address is as for ssh: user@host, or a host in "
        "~/.ssh/config. Shoe connects with your SSH key, or asks for the password, and "
        "installs its shoed there if it's missing (asking first). The color marks its "
        "windows and tabs.";
    _ok = [alert addButtonWithTitle:server == nil ? @"Add" : @"Save"];
    [alert addButtonWithTitle:@"Cancel"];
    _alert = alert;

    _name = [NSTextField textFieldWithString:server.name != nil ? server.name : @""];
    _name.placeholderString = @"Optional";
    _address = [NSTextField textFieldWithString:server != nil ? server.address : @""];
    _address.placeholderString = @"user@host";

    _color = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [_color addItemWithTitle:@""];  /* Automatic (updateAutomatic) */
    [_color.menu addItem:[NSMenuItem separatorItem]];
    for (size_t i = 0; i < BADGE_COLORS; i++) {
        [_color addItemWithTitle:[NSString stringWithFormat:@"%@ %@", @(badge_colors[i].emoji),
                                  @(badge_colors[i].name)]];
        _color.lastItem.representedObject = @(badge_colors[i].key);
        if (server.color != nil && strcmp(server.color.UTF8String, badge_colors[i].key) == 0)
            [_color selectItem:_color.lastItem];
    }
    [self updateAutomatic];

    NSGridView *grid = [NSGridView gridViewWithViews:@[
        @[[NSTextField labelWithString:@"Name:"], _name],
        @[[NSTextField labelWithString:@"Address:"], _address],
        @[[NSTextField labelWithString:@"Color:"], _color],
    ]];
    [grid columnAtIndex:0].xPlacement = NSGridCellPlacementTrailing;
    grid.rowAlignment = NSGridRowAlignmentFirstBaseline;
    grid.rowSpacing = 8;
    [_name.widthAnchor constraintEqualToConstant:200].active = YES;
    [_address.widthAnchor constraintEqualToConstant:200].active = YES;
    grid.frame = (NSRect){.size = grid.fittingSize};
    alert.accessoryView = grid;
    alert.window.initialFirstResponder = server == nil ? _address : _name;
    return self;
}

/* Automatic: the color picked by the address (as typed so far) */
- (void)updateAutomatic
{
    NSString *address = connections_address(self.address.stringValue);
    NSMenuItem *automatic = [self.color itemAtIndex:0];
    automatic.title = [NSString stringWithFormat:@"%@ Automatic",
                       @(badge_colors[picked_color(address != nil ? address : @"")].emoji)];
    [self.color synchronizeTitleAndSelectedItem];
}

- (NSString *)selectedColor
{
    return self.color.selectedItem.representedObject;
}

@end

/* The buttons below the list: +, −, and the actions' menu */
#define BUTTON_WIDTH 28

static NSString *const empty_default_text =
    @"No servers yet: add one with +.\n\n"
    "Shoe connects with SSH (with your SSH key, or a password), and installs its "
    "shoed there (one file, no sudo). Your sessions there keep running when the "
    "connection is lost, or Shoe quits.";

static BOOL
server_matches_query(FootServer *server, NSString *query)
{
    if (query.length == 0)
        return YES;

    NSArray<NSString *> *fields = @[
        server.title != nil ? server.title : @"",
        server.name != nil ? server.name : @"",
        server.address != nil ? server.address : @"",
        server.sshHostname != nil ? server.sshHostname : @"",
        server.sshUser != nil ? server.sshUser : @"",
        server.sshProxyJump != nil ? server.sshProxyJump : @"",
        server.tailscaleIP != nil ? server.tailscaleIP : @"",
        server.tailscaleDNS != nil ? server.tailscaleDNS : @"",
        server.tailscaleOS != nil ? server.tailscaleOS : @"",
        server.tailscale ? @"tailscale" : @"",
    ];
    for (NSString *field in fields) {
        if (field.length > 0 &&
            [field rangeOfString:query options:NSCaseInsensitiveSearch].location != NSNotFound)
        {
            return YES;
        }
    }
    return NO;
}

static NSString *
server_subtitle(FootServer *server)
{
    NSMutableArray<NSString *> *about = [NSMutableArray array];
    if (server.name != nil)
        [about addObject:server.address];
    else if (server.tailscaleDisplayName != nil &&
             ![server.tailscaleDisplayName isEqualToString:server.address])
    {
        [about addObject:server.address];
    }

    const BOOL diffHostname = server.sshHostname != nil &&
        [server.sshHostname caseInsensitiveCompare:server.address] != NSOrderedSame;
    const BOOL hasEndpoint = server.sshUser != nil || diffHostname || server.sshPort != nil;
    if (hasEndpoint) {
        NSString *host = server.sshHostname != nil ? server.sshHostname : server.address;
        NSMutableString *ep = [NSMutableString string];
        if (server.sshUser != nil)
            [ep appendFormat:@"%@@", server.sshUser];
        [ep appendString:host];
        if (server.sshPort != nil)
            [ep appendFormat:@":%@", server.sshPort];
        [about addObject:ep];
    }
    if (server.sshProxyJump != nil)
        [about addObject:[NSString stringWithFormat:@"via %@", server.sshProxyJump]];

    if (server.ssh_config && !server.saved && !hasEndpoint && server.sshProxyJump == nil)
        [about addObject:@"~/.ssh/config"];

    if (server.tailscale) {
        [about addObject:@"Tailscale"];
        if (server.tailscaleOS != nil)
            [about addObject:server.tailscaleOS];
        if (!server.tailscaleOnline)
            [about addObject:@"Offline"];
    }

    return [about componentsJoinedByString:@" · "];
}

static dispatch_queue_t
tailscale_queue(void)
{
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.screenisland.shoe.tailscale", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

@interface FootConnections : NSObject <NSTableViewDataSource, NSTableViewDelegate,
                                       NSWindowDelegate, NSMenuDelegate,
                                       NSSearchFieldDelegate>
@property (nonatomic) NSPanel *panel;
@property (nonatomic) NSSearchField *search;
@property (nonatomic) NSTableView *table;
@property (nonatomic) NSTextField *empty;
@property (nonatomic) NSSegmentedControl *buttons;   /* +, −, and the actions' menu */
@property (nonatomic) NSMenu *actions;
@property (nonatomic) NSButton *tab_button;
@property (nonatomic) NSButton *window_button;

@property (nonatomic) NSArray<FootServer *> *allServers;
@property (nonatomic) NSArray<FootServer *> *servers;
@property (nonatomic) NSDictionary<NSString *, FootServerStatus *> *status;

@property (nonatomic) NSArray<FootTailscalePeer *> *tailscalePeers;
@property (nonatomic) CFAbsoluteTime tailscaleFetchedAt;
@property (nonatomic) BOOL tailscaleFetching;
@end

static void
remotes_changed(const struct session_remote *remotes, size_t count, void *data);

@implementation FootConnections

- (NSMenuItem *)item:(NSString *)title action:(SEL)action
{
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:@""];
    item.target = self;
    return item;
}

- (void)createPanel
{
    NSPanel *panel = [[NSPanel alloc]
        initWithContentRect:NSMakeRect(0, 0, 520, 380)
                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                            NSWindowStyleMaskResizable
                    backing:NSBackingStoreBuffered
                      defer:YES];
    panel.title = @"Connections";
    panel.releasedWhenClosed = NO;
    panel.hidesOnDeactivate = NO;
    panel.contentMinSize = NSMakeSize(400, 260);
    panel.delegate = self;
    [panel center];
    [panel setFrameAutosaveName:@"Connections"];
    self.panel = panel;

    NSSearchField *search = [[NSSearchField alloc] init];
    search.placeholderString = @"Filter servers…";
    search.sendsWholeSearchString = NO;
    search.sendsSearchStringImmediately = YES;
    search.delegate = self;
    search.translatesAutoresizingMaskIntoConstraints = NO;
    self.search = search;

    NSTableView *table = [[NSTableView alloc] init];
    NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:@"server"];
    column.resizingMask = NSTableColumnAutoresizingMask;
    [table addTableColumn:column];
    table.headerView = nil;
    table.style = NSTableViewStyleFullWidth;
    table.rowHeight = 40;
    table.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;
    table.dataSource = self;
    table.delegate = self;
    table.target = self;
    table.doubleAction = @selector(newWindow:);
    table.menu = [[NSMenu alloc] init];
    table.menu.delegate = self;
    self.table = table;

    NSScrollView *scroll = [[NSScrollView alloc] init];
    scroll.documentView = table;
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;

    NSTextField *empty = [NSTextField wrappingLabelWithString:empty_default_text];
    empty.alignment = NSTextAlignmentCenter;
    empty.textColor = NSColor.secondaryLabelColor;
    empty.translatesAutoresizingMaskIntoConstraints = NO;
    self.empty = empty;

    NSSegmentedControl *buttons = [NSSegmentedControl
        segmentedControlWithImages:@[[NSImage imageNamed:NSImageNameAddTemplate],
                                     [NSImage imageNamed:NSImageNameRemoveTemplate],
                                     [NSImage imageNamed:NSImageNameActionTemplate]]
                      trackingMode:NSSegmentSwitchTrackingMomentary
                            target:self
                            action:@selector(buttonPressed:)];
    buttons.segmentStyle = NSSegmentStyleSmallSquare;
    for (NSInteger i = 0; i < 3; i++)
        [buttons setWidth:BUTTON_WIDTH forSegment:i];
    [buttons setToolTip:@"Add a server" forSegment:0];
    [buttons setToolTip:@"Remove the server from the list" forSegment:1];
    [buttons setToolTip:@"More" forSegment:2];
    buttons.translatesAutoresizingMaskIntoConstraints = NO;
    self.buttons = buttons;

    self.actions = [[NSMenu alloc] init];

    NSButton *tab_button = [NSButton buttonWithTitle:@"New Tab" target:self action:@selector(newTab:)];
    tab_button.translatesAutoresizingMaskIntoConstraints = NO;
    self.tab_button = tab_button;

    NSButton *window_button = [NSButton buttonWithTitle:@"New Window" target:self
                                              action:@selector(newWindow:)];
    window_button.keyEquivalent = @"\r";
    window_button.translatesAutoresizingMaskIntoConstraints = NO;
    self.window_button = window_button;

    NSView *content = panel.contentView;
    for (NSView *view in @[search, scroll, empty, buttons, tab_button, window_button])
        [content addSubview:view];

    [NSLayoutConstraint activateConstraints:@[
        [search.topAnchor constraintEqualToAnchor:content.topAnchor constant:16],
        [search.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20],
        [search.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20],

        [scroll.topAnchor constraintEqualToAnchor:search.bottomAnchor constant:10],
        [scroll.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20],
        [scroll.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20],

        [empty.centerXAnchor constraintEqualToAnchor:scroll.centerXAnchor],
        [empty.centerYAnchor constraintEqualToAnchor:scroll.centerYAnchor],
        [empty.widthAnchor constraintEqualToAnchor:scroll.widthAnchor multiplier:0.8],

        [buttons.topAnchor constraintEqualToAnchor:scroll.bottomAnchor constant:-1],
        [buttons.leadingAnchor constraintEqualToAnchor:scroll.leadingAnchor],

        [window_button.topAnchor constraintEqualToAnchor:buttons.bottomAnchor constant:16],
        [window_button.trailingAnchor constraintEqualToAnchor:scroll.trailingAnchor],
        [window_button.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20],
        [tab_button.trailingAnchor constraintEqualToAnchor:window_button.leadingAnchor constant:-12],
        [tab_button.centerYAnchor constraintEqualToAnchor:window_button.centerYAnchor],
    ]];
}

- (void)show
{
    if (self.panel == nil)
        [self createPanel];

    self.search.stringValue = @"";
    [self reload];
    if (self.servers.count > 0 && self.table.selectedRow < 0)
        [self.table selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
    [self.panel makeKeyAndOrderFront:nil];
    [self.panel makeFirstResponder:self.search];
    sessions_watch_remotes(app_wayland()->fdm, &remotes_changed, (__bridge void *)self);
    [self refreshTailscale];
}

- (void)windowWillClose:(NSNotification *)notification
{
    sessions_watch_remotes(NULL, NULL, NULL);
    self.status = nil;
}

/* ~/.ssh/config or Tailscale peers may have changed meanwhile */
- (void)windowDidBecomeKey:(NSNotification *)notification
{
    [self reload];
    [self refreshTailscale];
}

- (void)refreshTailscale
{
    if (self.tailscaleFetching)
        return;

    const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (self.tailscaleFetchedAt > 0 && now - self.tailscaleFetchedAt < TAILSCALE_CACHE_TTL)
        return;

    NSString *exe = tailscale_executable();
    if (exe == nil) {
        if (self.tailscalePeers.count > 0) {
            self.tailscalePeers = nil;
            [self reload];
        }
        return;
    }

    self.tailscaleFetching = YES;
    __weak FootConnections *weakSelf = self;

    dispatch_async(tailscale_queue(), ^{
        @autoreleasepool {
            NSArray<FootTailscalePeer *> *peers = nil;
            BOOL updateCacheTime = NO;

            NSTask *task = [[NSTask alloc] init];
            task.executableURL = [NSURL fileURLWithPath:exe];
            task.arguments = @[@"status", @"--json"];
            NSMutableDictionary<NSString *, NSString *> *taskEnv =
                [NSProcessInfo.processInfo.environment mutableCopy];
            taskEnv[@"TAILSCALE_BE_CLI"] = @"1";
            task.environment = taskEnv;
            task.standardInput = [NSFileHandle fileHandleWithNullDevice];
            task.standardError = [NSFileHandle fileHandleWithNullDevice];

            NSPipe *pipe = [NSPipe pipe];
            task.standardOutput = pipe;
            NSFileHandle *readHandle = pipe.fileHandleForReading;
            NSFileHandle *writeHandle = pipe.fileHandleForWriting;

            NSLock *lock = [[NSLock alloc] init];
            NSMutableData *output = [NSMutableData data];
            dispatch_semaphore_t exitSem = dispatch_semaphore_create(0);
            dispatch_semaphore_t eofSem = dispatch_semaphore_create(0);

            readHandle.readabilityHandler = ^(NSFileHandle *h) {
                NSData *chunk = h.availableData;
                if (chunk.length == 0) {
                    h.readabilityHandler = nil;
                    dispatch_semaphore_signal(eofSem);
                    return;
                }
                [lock lock];
                if (output.length < TAILSCALE_MAX_JSON) {
                    const NSUInteger keep = MIN(chunk.length, TAILSCALE_MAX_JSON - output.length);
                    [output appendBytes:chunk.bytes length:keep];
                }
                [lock unlock];
            };

            task.terminationHandler = ^(NSTask *t) {
                dispatch_semaphore_signal(exitSem);
            };

            NSError *launchErr = nil;
            BOOL sawEOF = NO;
            if ([task launchAndReturnError:&launchErr]) {
                /* Close parent's write end immediately so EOF arrives as soon as the child exits */
                [writeHandle closeAndReturnError:NULL];
                const dispatch_time_t exitDeadline =
                    dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC));
                if (dispatch_semaphore_wait(exitSem, exitDeadline) != 0) {
                    [task terminate];
                    const dispatch_time_t termDeadline =
                        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC));
                    if (dispatch_semaphore_wait(exitSem, termDeadline) != 0) {
                        const pid_t pid = task.processIdentifier;
                        if (pid > 0)
                            kill(pid, SIGKILL);
                        dispatch_semaphore_wait(exitSem,
                            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)));
                    }
                    readHandle.readabilityHandler = nil;
                    task.terminationHandler = nil;
                    updateCacheTime = YES;
                } else {
                    const dispatch_time_t eofDeadline =
                        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC));
                    sawEOF = dispatch_semaphore_wait(eofSem, eofDeadline) == 0;
                    readHandle.readabilityHandler = nil;
                    task.terminationHandler = nil;
                    updateCacheTime = YES;

                    if (task.terminationStatus == 0) {
                        [lock lock];
                        NSData *snapshot = [output copy];
                        [lock unlock];
                        peers = parse_tailscale_status(snapshot);
                    }
                }
            } else {
                [writeHandle closeAndReturnError:NULL];
                readHandle.readabilityHandler = nil;
                task.terminationHandler = nil;
                updateCacheTime = YES;
            }

            /* Only close explicitly once EOF stopped readabilityHandler; otherwise let ARC close it */
            if (sawEOF)
                [readHandle closeAndReturnError:NULL];

            dispatch_async(dispatch_get_main_queue(), ^{
                __strong FootConnections *strongSelf = weakSelf;
                if (strongSelf == nil)
                    return;
                strongSelf.tailscaleFetching = NO;
                if (updateCacheTime)
                    strongSelf.tailscaleFetchedAt = CFAbsoluteTimeGetCurrent();
                if (peers != nil)
                    strongSelf.tailscalePeers = peers;
                if (strongSelf.panel.visible)
                    [strongSelf reload];
            });
        }
    });
}

- (FootServer *)selected
{
    const NSInteger row = self.table.selectedRow;
    return row >= 0 && row < (NSInteger)self.servers.count ? self.servers[row] : nil;
}

/* The context menu's (the one right-clicked), else the one selected */
- (FootServer *)serverFor:(id)sender
{
    if ([sender isKindOfClass:[NSMenuItem class]] &&
        [[sender representedObject] isKindOfClass:[FootServer class]])
    {
        return [sender representedObject];
    }
    return self.selected;
}

- (void)reload
{
    [self reloadSelecting:self.selected.address];
}

- (void)applyFilterSelecting:(NSString *)address
{
    NSString *query = [self.search.stringValue stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (query == nil)
        query = @"";

    if (query.length == 0) {
        self.servers = self.allServers != nil ? self.allServers : @[];
    } else {
        NSMutableArray<FootServer *> *filtered = [NSMutableArray array];
        for (FootServer *server in self.allServers) {
            if (server_matches_query(server, query))
                [filtered addObject:server];
        }
        self.servers = filtered;
    }

    [self.table reloadData];

    const NSUInteger row = [self.servers indexOfObjectPassingTest:^BOOL(FootServer *s, NSUInteger i, BOOL *stop) {
        return address != nil && [s.address isEqualToString:address];
    }];
    if (row != NSNotFound) {
        [self.table selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection:NO];
        [self.table scrollRowToVisible:row];
    } else if (self.servers.count > 0) {
        [self.table selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
        [self.table scrollRowToVisible:0];
    }

    if (self.servers.count == 0) {
        self.empty.stringValue = self.allServers.count > 0
            ? @"No matching servers." : empty_default_text;
        self.empty.hidden = NO;
    } else {
        self.empty.hidden = YES;
    }
    [self selectionChanged];
}

- (void)reloadSelecting:(NSString *)address
{
    self.allServers = all_servers(self.status, self.tailscalePeers);
    [self applyFilterSelecting:address];
}

- (void)controlTextDidChange:(NSNotification *)notification
{
    if (notification.object == self.search)
        [self applyFilterSelecting:self.selected.address];
}

- (BOOL)control:(NSControl *)control textView:(NSTextView *)textView doCommandBySelector:(SEL)selector
{
    if (control != self.search)
        return NO;

    const NSInteger count = (NSInteger)self.servers.count;
    if (selector == @selector(moveDown:)) {
        if (count > 0) {
            const NSInteger cur = self.table.selectedRow;
            const NSInteger next = cur < 0 ? 0 : (cur + 1) % count;
            [self.table selectRowIndexes:[NSIndexSet indexSetWithIndex:next] byExtendingSelection:NO];
            [self.table scrollRowToVisible:next];
        }
        return YES;
    }
    if (selector == @selector(moveUp:)) {
        if (count > 0) {
            const NSInteger cur = self.table.selectedRow;
            const NSInteger prev = cur <= 0 ? count - 1 : cur - 1;
            [self.table selectRowIndexes:[NSIndexSet indexSetWithIndex:prev] byExtendingSelection:NO];
            [self.table scrollRowToVisible:prev];
        }
        return YES;
    }
    if (selector == @selector(insertNewline:)) {
        if (self.selected != nil)
            [self newWindow:nil];
        return YES;
    }
    if (selector == @selector(cancelOperation:)) {
        if (self.search.stringValue.length > 0) {
            self.search.stringValue = @"";
            [self applyFilterSelecting:self.selected.address];
        } else {
            [self.panel performClose:nil];
        }
        return YES;
    }
    return NO;
}

- (void)selectionChanged
{
    FootServer *server = self.selected;
    self.window_button.enabled = self.tab_button.enabled = server != nil;
    [self.buttons setEnabled:server.saved forSegment:1];
    [self.buttons setEnabled:server != nil forSegment:2];
}

- (void)tableViewSelectionDidChange:(NSNotification *)notification
{
    [self selectionChanged];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)table
{
    return self.servers.count;
}

- (NSView *)tableView:(NSTableView *)table viewForTableColumn:(NSTableColumn *)column row:(NSInteger)row
{
    FootServerCell *cell = [table makeViewWithIdentifier:@"server" owner:self];
    if (cell == nil) {
        cell = [[FootServerCell alloc] init];
        cell.identifier = @"server";
    }

    FootServer *server = self.servers[row];
    FootServerStatus *status = self.status[server.address];

    cell.title.stringValue = server.title;

    NSString *subtitle = server_subtitle(server);
    cell.subtitle.stringValue = subtitle;
    cell.subtitle.hidden = subtitle.length == 0;

    cell.badge.stringValue = @(badge_colors[badge_color(server.address, server.color)].emoji);

    NSString *symbol;
    NSColor *color;
    NSString *text = status_text(status, &symbol, &color);
    cell.status.stringValue = text;
    cell.status.toolTip = text.length > 0 ? text : nil;
    cell.status_icon.image = symbol != nil
        ? [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil] : nil;
    cell.status_icon.contentTintColor = color;
    return cell;
}

/*
 * Actions
 */

- (void)newWindow:(id)sender
{
    /* (Double-clicked: not on an empty row) */
    if (sender == self.table && self.table.clickedRow < 0)
        return;

    FootServer *server = [self serverFor:sender];
    if (server != nil)
        app_open_on(server.address, false);
}

- (void)newTab:(id)sender
{
    FootServer *server = [self serverFor:sender];
    if (server != nil)
        app_open_on(server.address, true);
}

/* Esc */
- (void)cancelOperation:(id)sender
{
    [self.panel performClose:sender];
}

- (void)buttonPressed:(NSSegmentedControl *)sender
{
    switch (sender.selectedSegment) {
    case 0:
        [self edit:nil];
        break;
    case 1:
        [self removeFromList:sender];
        break;
    case 2:
        [self.actions removeAllItems];
        [self.actions addItem:[self item:@"Edit…" action:@selector(editServer:)]];
        [self.actions addItem:[self item:@"Remove shoed from Server…" action:@selector(removeFootd:)]];
        for (NSMenuItem *item in [self portItemsFor:self.selected])
            [self.actions addItem:item];

        /* Below the button */
        [self.actions popUpMenuPositioningItem:nil
                                    atLocation:NSMakePoint(2 * BUTTON_WIDTH,
                                                           sender.isFlipped ? NSMaxY(sender.bounds) + 4 : -4)
                                        inView:sender];
        break;
    }
}

- (void)addServer:(id)sender
{
    [self edit:nil];
}

- (void)editServer:(id)sender
{
    FootServer *server = [self serverFor:sender];
    if (server != nil)
        [self edit:server];
}

- (void)removeFromList:(id)sender
{
    FootServer *server = [self serverFor:sender];
    if (server == nil || !server.saved)
        return;

    forget_server(server.address);
    [self reloadSelecting:nil];
}

- (void)removeFootd:(id)sender
{
    FootServer *server = [self serverFor:sender];
    if (server != nil)
        app_remove_footd(server.address);
}

/* For a menu: its ports that are open here, to close (after a separator; none: nothing) */
- (NSArray<NSMenuItem *> *)portItemsFor:(FootServer *)server
{
    NSMutableArray<NSMenuItem *> *items = [NSMutableArray array];
    FootServerStatus *status = server != nil ? self.status[server.address] : nil;
    for (NSNumber *port in status.ports) {
        if (items.count == 0)
            [items addObject:[NSMenuItem separatorItem]];

        NSMenuItem *item = [self item:[NSString stringWithFormat:@"Close Port %@", port]
                               action:@selector(closePort:)];
        item.representedObject = server;
        item.tag = port.integerValue;
        [items addObject:item];
    }
    return items;
}

- (void)closePort:(NSMenuItem *)sender
{
    FootServer *server = [self serverFor:sender];
    if (server != nil && sender.tag > 0 && sender.tag <= UINT16_MAX)
        sessions_close_port(server.address.UTF8String, sender.tag);
}

/* Adding one ('server' nil), or changing its name, address or color */
- (void)edit:(FootServer *)server
{
    FootServerEditor *editor = [[FootServerEditor alloc] initWithServer:server];
    NSAlert *alert = editor.alert;
    NSTextField *name = editor.name;
    NSTextField *address = editor.address;
    NSButton *ok = editor.ok;

    /* Only with an address */
    ok.enabled = connections_address(address.stringValue) != nil;
    id observer = [NSNotificationCenter.defaultCenter
        addObserverForName:NSControlTextDidChangeNotification
                    object:address
                     queue:nil
                usingBlock:^(NSNotification *notification) {
        ok.enabled = connections_address(address.stringValue) != nil;
        [editor updateAutomatic];
    }];

    [alert beginSheetModalForWindow:self.panel completionHandler:^(NSModalResponse response) {
        [NSNotificationCenter.defaultCenter removeObserver:observer];

        NSString *new_address = connections_address(address.stringValue);
        if (response != NSAlertFirstButtonReturn || new_address == nil)
            return;

        NSString *new_name = [name.stringValue stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet];
        save_server(server.saved ? server.address : nil, new_address,
                    new_name.length > 0 ? new_name : nil, editor.selectedColor);
        self.search.stringValue = @"";
        [self reloadSelecting:new_address];
    }];
}

/* The context menu: the server right-clicked */
- (void)menuNeedsUpdate:(NSMenu *)menu
{
    [menu removeAllItems];

    const NSInteger row = self.table.clickedRow;
    if (row < 0 || row >= (NSInteger)self.servers.count) {
        [menu addItem:[self item:@"Add Server…" action:@selector(addServer:)]];
        return;
    }

    FootServer *server = self.servers[row];
    NSArray<NSMenuItem *> *items = @[
        [self item:@"New Window" action:@selector(newWindow:)],
        [self item:@"New Tab" action:@selector(newTab:)],
        [NSMenuItem separatorItem],
        [self item:@"Edit…" action:@selector(editServer:)],
        [self item:[NSString stringWithFormat:@"Remove shoed from %@…", server.title]
            action:@selector(removeFootd:)],
    ];
    if (server.saved) {
        items = [items arrayByAddingObjectsFromArray:@[
            [NSMenuItem separatorItem],
            [self item:@"Remove from List" action:@selector(removeFromList:)],
        ]];
    }
    for (NSMenuItem *item in items) {
        item.representedObject = server;
        [menu addItem:item];
    }
    for (NSMenuItem *item in [self portItemsFor:server])
        [menu addItem:item];
}

/* footd's connections changed (or footd is gone: 'remotes' NULL) */
- (void)setRemotes:(const struct session_remote *)remotes count:(size_t)count
{
    NSMutableDictionary *status = [NSMutableDictionary dictionary];
    for (size_t i = 0; i < count; i++) {
        NSString *host = [NSString stringWithUTF8String:remotes[i].host];
        if (host == nil)
            continue;

        FootServerStatus *s = [[FootServerStatus alloc] init];
        s.state = remotes[i].state;
        s.sessions = remotes[i].sessions;
        s.detail = remotes[i].detail != NULL ? [NSString stringWithUTF8String:remotes[i].detail] : nil;

        NSMutableArray<NSNumber *> *ports = [NSMutableArray array];
        NSMutableArray<NSNumber *> *local_ports = [NSMutableArray array];
        for (size_t j = 0; j < remotes[i].port_count; j++) {
            [ports addObject:@(remotes[i].ports[j].port)];
            [local_ports addObject:@(remotes[i].ports[j].local_port)];
        }
        s.ports = ports;
        s.local_ports = local_ports;
        status[host] = s;
    }
    self.status = status;
    [self reload];
}

@end

static FootConnections *connections;

static void
remotes_changed(const struct session_remote *remotes, size_t count, void *data)
{
    [connections setRemotes:remotes count:count];
}

void
connections_show(void)
{
    if (connections == nil)
        connections = [[FootConnections alloc] init];
    [connections show];
}

UNITTEST
{
    @autoreleasepool {
        /* Tokenizer: optional '=', spaces around '=', quoted values, comments */
        NSString *key = nil;
        NSArray<NSString *> *vals = nil;
        xassert(!ssh_parse_line("   # Host ignored", &key, &vals));
        xassert(ssh_parse_line("Host = foo \"quoted-bar\" # comment", &key, &vals));
        xassert([key isEqualToString:@"Host"]);
        xassert(([vals isEqualToArray:@[@"foo", @"quoted-bar"]]));

        xassert(ssh_parse_line("Include=\"~/Library/Application Support/ssh/conf.d/*.conf\"",
                               &key, &vals));
        xassert([key isEqualToString:@"Include"]);
        xassert(([vals isEqualToArray:@[@"~/Library/Application Support/ssh/conf.d/*.conf"]]));

        /* Parser + first-match-wins metadata + Include with spaces + Match isolation */
        char tmpl[] = "/tmp/shoe-ssh-test-XXXXXX";
        char *dir = mkdtemp(tmpl);
        xassert(dir != NULL);

        char *subdir = xasprintf("%s/sub dir", dir);
        xassert(mkdir(subdir, 0700) == 0);
        char *inc = xasprintf("%s/extra.conf", subdir);
        FILE *f = fopen(inc, "w");
        xassert(f != NULL);
        fprintf(f,
                "Host prod-web prod-api\n"
                "  User deploy\n"
                "  Port 2222\n"
                "  HostName %%h.internal\n"
                "Host *\n"
                "  ProxyJump bastion\n"
                "  User fallback\n");
        fclose(f);

        char *cfg = xasprintf("%s/config", dir);
        f = fopen(cfg, "w");
        xassert(f != NULL);
        fprintf(f,
                "Host = alpha\n"
                "  HostName 10.0.0.1\n"
                "  Port 22\n"
                "  ProxyJump none\n"
                "Host \"quoted-host\" *.ignored !negated\n"
                "  User alice\n"
                "Match exec true\n"
                "  User should-not-apply\n"
                "Include \"%s/sub dir/*.conf\"\n"
                "Host *\n"
                "  User global\n", dir);
        fclose(f);

        NSArray<FootSSHHost *> *entries = ssh_config_load_path(cfg, dir);
        NSMutableDictionary<NSString *, FootSSHHost *> *byAddr = [NSMutableDictionary dictionary];
        for (FootSSHHost *h in entries)
            byAddr[h.address] = h;

        xassert(byAddr[@"alpha"] != nil);
        xassert([byAddr[@"alpha"].hostname isEqualToString:@"10.0.0.1"]);
        xassert(byAddr[@"alpha"].port == nil);        /* Port 22 omitted */
        xassert(byAddr[@"alpha"].proxyJump == nil);   /* ProxyJump none omitted */
        xassert([byAddr[@"alpha"].user isEqualToString:@"fallback"]);

        xassert(byAddr[@"quoted-host"] != nil);
        xassert([byAddr[@"quoted-host"].user isEqualToString:@"alice"]);
        xassert([byAddr[@"quoted-host"].proxyJump isEqualToString:@"bastion"]);

        xassert(byAddr[@"prod-web"] != nil);
        xassert([byAddr[@"prod-web"].hostname isEqualToString:@"prod-web.internal"]);
        xassert([byAddr[@"prod-web"].user isEqualToString:@"deploy"]);
        xassert([byAddr[@"prod-web"].port isEqualToString:@"2222"]);
        xassert([byAddr[@"prod-web"].proxyJump isEqualToString:@"bastion"]);

        xassert(byAddr[@"prod-api"] != nil);
        xassert(byAddr[@"*.ignored"] == nil);
        xassert(byAddr[@"!negated"] == nil);
        xassert(byAddr[@"*"] == nil);
        xassert(![byAddr[@"quoted-host"].user isEqualToString:@"should-not-apply"]);

        unlink(inc);
        rmdir(subdir);
        unlink(cfg);
        rmdir(dir);
        free(inc);
        free(subdir);
        free(cfg);

        /* Tailscale status parsing & filtering */
        NSString *json =
            @"{\"BackendState\":\"Running\",\"Peer\":{"
             "\"1\":{\"DNSName\":\"devbox.tail.ts.net.\",\"HostName\":\"devbox\","
             "\"TailscaleIPs\":[\"fd7a::1\",\"100.64.0.10\"],\"OS\":\"linux\",\"Online\":true},"
             "\"2\":{\"DNSName\":\"iphone.tail.ts.net.\",\"OS\":\"iOS\",\"Online\":true},"
             "\"3\":{\"DNSName\":\"mullvad.mullvad.ts.net.\",\"OS\":\"linux\",\"Online\":true,"
             "\"ExitNodeOption\":true,\"Location\":{\"Country\":\"Germany\"}},"
             "\"4\":{\"DNSName\":\"old.tail.ts.net.\",\"OS\":\"linux\",\"Online\":true,\"Expired\":true},"
             "\"5\":{\"DNSName\":\"\",\"HostName\":\"winbox\",\"TailscaleIPs\":[\"100.64.0.20\"],"
             "\"OS\":\"windows\",\"Online\":false}"
             "}}";
        NSArray<FootTailscalePeer *> *peers =
            parse_tailscale_status([json dataUsingEncoding:NSUTF8StringEncoding]);
        xassert(peers.count == 2);

        NSMutableDictionary<NSString *, FootServer *> *merged = [NSMutableDictionary dictionary];
        FootServer *ssh = [[FootServer alloc] init];
        ssh.address = @"my-dev";
        ssh.ssh_config = YES;
        ssh.sshHostname = @"100.64.0.10";
        merged[ssh.address] = ssh;

        merge_tailscale_peers(merged, peers);
        xassert(merged.count == 2);
        xassert(merged[@"my-dev"].tailscale);
        xassert(merged[@"my-dev"].tailscaleOnline);
        xassert([merged[@"my-dev"].tailscaleOS isEqualToString:@"Linux"]);
        xassert(merged[@"100.64.0.20"] != nil);
        xassert([merged[@"100.64.0.20"].tailscaleDisplayName isEqualToString:@"winbox"]);
        xassert(!merged[@"100.64.0.20"].tailscaleOnline);

        /* Non-running daemon yields empty array */
        NSData *stopped = [@"{\"BackendState\":\"Stopped\"}" dataUsingEncoding:NSUTF8StringEncoding];
        xassert(parse_tailscale_status(stopped).count == 0);

        /* Exact OpenSSH '*'/'?' matcher (brackets and backslash are literal) */
        xassert(ssh_match_glob("prod-*", "prod-web"));
        xassert(!ssh_match_glob("[a]x", "ax"));
        xassert(ssh_match_glob("[a]x", "[a]x"));
        xassert(ssh_match_glob("a\\b", "a\\b"));

        /* Global options before first Host and Match all */
        char gtmpl[] = "/tmp/shoe-ssh-global-XXXXXX";
        char *gdir = mkdtemp(gtmpl);
        xassert(gdir != NULL);
        char *gcfg = xasprintf("%s/config", gdir);
        FILE *gf = fopen(gcfg, "w");
        xassert(gf != NULL);
        fprintf(gf,
                "User topglobal\n"
                "Match all\n"
                "  Port 2200\n"
                "Host box\n"
                "  User ignored-later\n");
        fclose(gf);
        NSArray<FootSSHHost *> *gentries = ssh_config_load_path(gcfg, gdir);
        xassert(gentries.count == 1);
        xassert([gentries[0].user isEqualToString:@"topglobal"]);
        xassert([gentries[0].port isEqualToString:@"2200"]);
        unlink(gcfg);
        rmdir(gdir);
        free(gcfg);

        /* Alias must not shadow a different HostName during Tailscale dedup; saved peer keeps title */
        FootTailscalePeer *p1 = [[FootTailscalePeer alloc] init];
        p1.address = @"db.other.ts.net";
        p1.shortName = @"db";
        p1.dnsName = @"db.other.ts.net";
        p1.ips = @[@"100.64.0.99"];
        p1.online = YES;
        FootTailscalePeer *p2 = [[FootTailscalePeer alloc] init];
        p2.address = @"gpu.tail.ts.net";
        p2.shortName = @"gpu";
        p2.dnsName = @"gpu.tail.ts.net";
        p2.ips = @[@"100.64.0.50"];
        p2.online = YES;

        NSMutableDictionary<NSString *, FootServer *> *dmap = [NSMutableDictionary dictionary];
        FootServer *sshDb = [[FootServer alloc] init];
        sshDb.address = @"db";
        sshDb.ssh_config = YES;
        sshDb.sshHostname = @"203.0.113.5";
        dmap[sshDb.address] = sshDb;
        FootServer *savedGpu = [[FootServer alloc] init];
        savedGpu.address = @"gpu.tail.ts.net";
        savedGpu.saved = YES;
        dmap[savedGpu.address] = savedGpu;

        merge_tailscale_peers(dmap, @[p1, p2]);
        xassert(!dmap[@"db"].tailscale);
        xassert(dmap[@"db.other.ts.net"] != nil);
        xassert([dmap[@"gpu.tail.ts.net"].title isEqualToString:@"gpu"]);
    }
}
