// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
// helper sections for the copy debug report (machine, displays, changed settings) and the privacy scrubbing.
#import <AVFoundation/AVFoundation.h>
#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <Security/Security.h>
#include "debugreport.h"
#include "common.h"
#include "detail.h"
#include "framegen.h"
#include "fit.h"
#include <sys/sysctl.h>
#include <unistd.h>
#include <algorithm>
#include <vector>

namespace debugreport {

static std::string str(NSString *s) { return s ? std::string(s.UTF8String ?: "") : std::string(); }
static NSString *ns(const std::string &s) { return [NSString stringWithUTF8String:s.c_str()]; }

static std::string join(const std::vector<std::string> &v) {
    std::string o;
    for (size_t i = 0; i < v.size(); i++) o += (i ? "\n  " : "  ") + v[i];
    return o;
}

static std::string sysStr(const char *name) {
    size_t n = 0;
    if (sysctlbyname(name, nullptr, &n, nullptr, 0) || !n) return "";
    std::string s(n, '\0');
    if (sysctlbyname(name, &s[0], &n, nullptr, 0)) return "";
    s.resize(strnlen(s.c_str(), n));
    return s;
}

static bool sysInt(const char *name, uint64_t &out) {
    uint64_t v = 0;
    size_t n = sizeof v;
    if (sysctlbyname(name, &v, &n, nullptr, 0)) return false;
    if (n == 4) v = (uint32_t)v;
    out = v;
    return true;
}

static std::string hz(double v) {
    char b[32];
    snprintf(b, sizeof b, "%.2f", v);
    std::string s = b;
    while (s.back() == '0') s.pop_back();
    if (s.back() == '.') s.pop_back();
    return s;
}

static bool isHex(const std::string &s) {
    for (char c : s) if (!isxdigit((unsigned char)c)) return false;
    return !s.empty();
}

// a few hex digits of a hash of the whole id: two devices of the same kind can be told apart, the id cannot be read back
std::string idHash(const std::string &id) {
    uint32_t h = 2166136261u; // fnv-1a
    for (unsigned char c : id) { h ^= c; h *= 16777619u; }
    char b[16];
    snprintf(b, sizeof b, "#%04x", (h ^ (h >> 16)) & 0xffff);
    return b;
}

// audio > output's setting as the report may show it: the uid carries the maker, the product, a serial or a
// bluetooth address, so only its hash
std::string outLabel(const std::string &uid) { return uid.empty() ? "automatic" : "(a chosen output " + idHash(uid) + ")"; }

std::string shortId(const std::string &id) {
    size_t c = id.find(':');
    if (c == std::string::npos) return "";
    std::string pre = id.substr(0, c), rest = id.substr(c + 1);
    if (pre == "avf") {
        if (rest.compare(0, 2, "0x") == 0 && rest.size() >= 17 && isHex(rest.substr(2))) { // the location's leading zero can be missing
            std::string t = rest.substr(rest.size() - 8);
            return "avf usb " + t.substr(0, 4) + ":" + t.substr(4);
        }
        return "avf";
    }
    if (pre == "replay") {
        size_t s = rest.rfind('/');
        return "replay:" + (s == std::string::npos ? rest : rest.substr(s + 1));
    }
    return rest.size() <= 4 ? id : pre;
}

namespace {
struct Rule { NSRegularExpression *re; NSString *tpl; };

NSRegularExpression *rx(NSString *p) {
    return [NSRegularExpression regularExpressionWithPattern:p options:0 error:nil];
}

// the parts of a device name around an owner. an apple device word is kept, and so is what kind of part it is
// (camera, microphone, in a few languages); a name is a capitalised word that is neither, with "de la", "van der" in it
#define MODEL_RE "(?:iPhone|iPad|iPod|iMac|MacBook|Mac|AirPods|HomePod|Apple|Beats|Vision)(?!\\p{Ll})"
#define ROLE_RE "(?i:camera|kamera|caméra|cámara|câmera|fotocamera|microphone|mikrofon|micro|micrófono|microfono|microfone|microfoon)(?!\\p{L})"
#define WORD_RE "(?!" MODEL_RE ")(?!" ROLE_RE ")\\p{Lu}[\\p{L}\\p{M}'’.-]*"
#define PART_RE "(?:de|da|do|dos|das|del|della|di|van|von|der|den|la|le|du|y|e|zu)"
#define PREP_RE "(?:von|van|de|di|da|do|dos|das)"
#define OWNER_RE WORD_RE "(?:(?: " PART_RE ")* " WORD_RE "){0,3}"
// a personal apple device in a name: then the name is rebuilt from the device words, the words right after them that
// say which one (pro, max, 15) and the kind words, and everything else goes, whatever the order or the owner's script
// ("alex iphone", "alexin iphone", "アレックスのiphone", "iphone (alex)", "alex's iphone" in capitals, "alex mac"). "apple" alone or a
// screen ("apple cinema display") is not one, nor a card made "for mac" or "(for ipad)": its own name stays
#define DEVW_RE "(?:(?<!\\p{Latin})(?i:iPhone|iPad|iPod|iMac|MacBook|AirPods|HomePod)(?!\\p{Latin})|(?<!\\p{Latin})Mac(?!\\p{Latin})|(?:Apple (?:Watch|TV|Vision)|Vision Pro)(?!\\p{Ll}))"
#define BEATS_RE "(?:Beats|Powerbeats)(?!\\p{Ll})"
// every apostrophe look-alike a name can carry: ' ’ ʼ ‘ ´ ` ′ ＇ ("jane´s", typed on a german or spanish keyboard)
#define APOS_RE "['’ʼ‘´`′＇]"
// a latin-script owner before a chinese, japanese or korean possessive ("jane的airpods", "janeのairpods"), not a
// device or connection word ("bluetooth的airpods"). one word in running text; a bare name may have two ("jane doeの")
#define LATINPOSS_RE "(?!(?i:bluetooth|usb|wireless|wired|apple|mac|iphone|ipad)(?:的|の|의))[A-Za-z][\\p{L}\\p{M}\\p{N}._-]{0,30}?(?:的|の|의) ?"
// where a name starts in a line: line start, after ": ", "-> ", "(", a quote, an emoji, "from ", "on ", "to "
#define START_MID_RE "(?:(?<=[:(\\[>,;|\"“„«\\p{So}] )|(?<=[(\\[\"“„«‘])|(?<=\\b(?:from|on|to) ))"
#define START_RE "(?:^|" START_MID_RE ")"
#define LATINPOSS2_RE "(?:[A-Za-z][\\p{L}\\p{M}\\p{N}._-]* )?" LATINPOSS_RE
#define NOTFOR_RE "(?<![Ff]or )(?<![Ff]or \\()"
#define TRIG_RE NOTFOR_RE "(?:" DEVW_RE "|" BEATS_RE ")"
#define QUAL_RE "(?:Pro|Max|Air|mini|Studio|Plus|Ultra|SE|touch|Watch|TV|Vision|\\d+(?:\\.\\d+)?)(?![\\p{L}\\p{N}])"
#define BQUAL_RE "(?:Fit|Flex|Studio|Solo\\d*|Buds\\+?|Pill\\+?|Pro|Plus|Max|X|\\d+)(?![\\p{L}\\p{N}])" // beats models: fit pro, studio buds+, solo3
#define KEEP_RE NOTFOR_RE "(?:" BEATS_RE "(?: +" BQUAL_RE ")*|" DEVW_RE "(?: +" QUAL_RE ")*)|(?<!\\p{L})(?:" ROLE_RE "|Desk View(?!\\p{L})|Sidecar(?: Display)?(?!\\p{L})|\\(\\d+\\))"
// a localised built-in or other device as macos names its parts: "câmera do studio display", "micrófono de logitech
// brio". what follows is kept as a device only when it looks like one (a digit, two capitals in a row, or a screen
// or camera word); else it is taken as an owner ("kamera von alex", "câmera do joão" lose it)
#define ROLEOF_RE "^" ROLE_RE " (?:de|da|do|dos|das|del|della|di|du|des|von|van|of) (?=\\p{Lu})"
#define PRODUCT_RE "\\p{N}|\\p{Lu}{2}|(?<!\\p{L})(?i:display|studio|webcam|facecam|capture|retina|facetime|monitor)(?!\\p{L})"
// an owner behind a device: words without digits up to the end, a closing quote or bracket, or a kind word ("bose qc35
// ii von alex"; "philips de luxe 4k" stays, a name has no 4k after it)
#define NAMEW_RE "[^\\s„“”\"«»()\\[\\]\\p{N}]+"
#define TAIL_RE NAMEW_RE "(?: (?!" ROLE_RE ")" NAMEW_RE "){0,5}(?: \\d{1,2})?(?=$| ?[”\"»’)\\]]| \\(| " ROLE_RE ")" // "von alex 2" too

// what a mac knows about its owner: home folder, host name, full name. made of given ones for the self-test
std::vector<Rule> machineRulesOf(NSString *home, NSString *host, NSString *full) {
    std::vector<Rule> r;
    if (home.length > 1) r.push_back({rx([NSRegularExpression escapedPatternForString:home]), @"~"});
    r.push_back({rx(@"/Users/[^/\\s]+"), @"~"});
    if ([host.lowercaseString hasSuffix:@".local"]) host = [host substringToIndex:host.length - 6];
    if (host.length >= 3) {
        NSString *e = [NSRegularExpression escapedPatternForString:host];
        r.push_back({rx([NSString stringWithFormat:@"%@(?:\\.local)?", e]), @"(host)"});
    }
    if (full.length >= 3)
        r.push_back({rx([NSString stringWithFormat:@"(?<![\\p{L}\\p{N}_])%@(?![\\p{L}\\p{N}_](?<![的の의]))", // "jane doe的airpods" too
                                                   [NSRegularExpression escapedPatternForString:full]]), @"(name)"});
    return r;
}

// this mac's own
const std::vector<Rule> &machineRules() {
    static std::vector<Rule> r;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        char hb[256] = {};
        gethostname(hb, sizeof hb - 1); // not NSProcessInfo.hostName: that can wait on the network, on the main thread
        r = machineRulesOf(NSHomeDirectory(), @(hb), NSFullUserName());
    });
    return r;
}

// the same on every mac, in the order they must run
// an owner's name in front of a device, "alex's iphone camera", "alex smith’s airpods pro", "james’ ipad": the owner
// goes. without the apostrophe ("alexs ipad", swedish too) only in front of an apple device word
const std::vector<Rule> &frontRules() {
    static std::vector<Rule> r;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        r.push_back({rx(@"(?<![\\p{L}\\p{N}])(?:\\p{Lu}[\\p{L}.-]* )?\\p{Lu}[\\p{L}\\p{N}._-]*(?:" APOS_RE "s|s" APOS_RE ") (?=\\p{Lu}|\\p{Ll}*[A-Z])"), @""});
        r.push_back({rx(@"(?<![\\p{L}\\p{N}])(?:\\p{Lu}[\\p{L}.-]* )?\\p{Lu}[\\p{L}\\p{N}._-]*s (?=" MODEL_RE ")"), @""});
    });
    return r;
}

// usb serials, mac addresses and other long ids
const std::vector<Rule> &idRules() {
    static std::vector<Rule> r;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        r.push_back({rx(@"(?<![0-9a-fA-F])[0-9a-fA-F]{2}(?:[:-][0-9a-fA-F]{2}){5}(?![0-9a-fA-F])"), @"(id)"}); // a mac address (bluetooth audio ids)
        r.push_back({rx(@"0x[0-9a-fA-F]{7,8}([0-9a-fA-F]{4})([0-9a-fA-F]{4})(?![0-9a-fA-F])"), @"usb $1:$2"});
        r.push_back({rx(@"0x[0-9a-fA-F]{12,}"), @"(id)"});
        r.push_back({rx(@"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"), @"(id)"});
        r.push_back({rx(@"[0-9a-fA-F]{24,}"), @"(id)"});
    });
    return r;
}

// running text: owner in front, then behind ("iphone von alex", "iphone de alex", "iphone d’alex", "ipad van jan de
// vries", "iphone di marco"; only a capitalised name, and not a device word: "microfone do macbook pro" stays), then ids
const std::vector<Rule> &rules() {
    static std::vector<Rule> r;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        r = frontRules();
        // (p{Co}: a known device name held out by scrubKnown's mark, "airpods pro von alex" with "airpods pro" listed)
        r.push_back({rx(@"(?<=[\\p{L}\\p{N}\\p{Pf}\\p{Pe}\\p{Co}\"'’]) " PREP_RE " [„“\"«]?" OWNER_RE), @""});
        r.push_back({rx(@"(?<=[\\p{L}\\p{N}\\p{Co}]) d['’]" OWNER_RE), @""});
        // a mac's or a phone's network name, "janes-macbook-pro.local", "mary-anns-ipad": the device part stays
        // a latin owner before a cjk possessive in front of an apple name ("jane的iphone相机")
        r.push_back({rx(@START_MID_RE LATINPOSS2_RE "(?=" MODEL_RE ")"), @""}); // two words where a name starts ("jane smith的")
        r.push_back({rx(@"(?<![\\p{L}\\p{N}_])" LATINPOSS_RE "(?=" MODEL_RE ")"), @""});
        // a mac's or a phone's network name, "janes-macbook-pro.local", "mary-anns-ipad": the device part stays. only a
        // possessive-looking part ("janes-") or a .local name, so "made-for-ipad" and "thunderbolt-3-mac" stay; a product
        // word ending in s right before the device is not one ("airpods-iphone", "wireless-mac"). not before a full stop:
        // "cases-iphone." reads as a sentence's end as well as "janes-iphone." (the non-latin owner below has no such s)
        r.push_back({rx(@"(?<![\\p{L}\\p{N}._-])(?:[\\p{L}\\p{N}]+-)*(?!(?i:airpods|wireless|plus|pros?|homepods?|beats|headphones|speakers)-)[\\p{L}\\p{N}]*[sS]-(?=(?i:macbook|imac|mac|iphone|ipad)(?:-[\\p{L}\\p{N}]+)*(?:\\.local)?(?![\\p{L}\\p{N}.-]))"), @""});
        r.push_back({rx(@"(?<![\\p{L}\\p{N}._-])(?:[\\p{L}\\p{N}]+-)+(?=(?i:macbook|imac|mac|iphone|ipad)(?:-[\\p{L}\\p{N}]+)*\\.local(?![\\p{L}\\p{N}-]))"), @""});
        r.push_back({rx(@"(?<![\\p{L}\\p{N}._-])(?:[\\p{L}\\p{N}]+-)*[\\p{L}\\p{N}]*[\\p{L}&&[^\\p{Latin}]][\\p{L}\\p{N}]*-(?=(?i:macbook|imac|mac|iphone|ipad)(?:-[\\p{L}\\p{N}]+)*(?:\\.local)?(?![\\p{L}\\p{N}-]|\\.[\\p{L}\\p{N}]))"), @""}); // a non-latin owner: "алекс-macbook-pro"
        r.insert(r.end(), idRules().begin(), idRules().end());
    });
    return r;
}

// a bare device name, nothing after it: the owner behind it goes, lower case too ("iphone von alex", "kamera von „iphone
// von alex“" keeps "kamera von „iphone“"), in front with an apostrophe, capitals too ("jean’s bose"), and before a
// chinese, japanese or korean possessive ("张伟的galaxy buds", "알렉스의 galaxy buds")
const std::vector<Rule> &nameRules() {
    static std::vector<Rule> r;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        r.push_back({rx(@"(?<=[\\p{L}\\p{N}\\p{Pf}\\p{Pe}\"'’]) " PREP_RE " (?:[„“\"«‘] ?)?(?!" MODEL_RE ")" TAIL_RE "(?: ?[”\"»’])?"), @""});
        r.push_back({rx(@"(?<=[\\p{L}\\p{N}]) d['’](?!" MODEL_RE ")" TAIL_RE), @""});
        r.push_back({rx(@"^(?:[\\p{L}\\p{N}._-]+ )?[\\p{L}\\p{N}._-]+(?:" APOS_RE "[sS]|[sS]" APOS_RE ") (?=\\p{Lu}|\\p{Ll}*[A-Z])"), @""});
        r.push_back({rx(@"^(?:[\\p{L}\\p{N}._-]+ )?[\\p{L}\\p{N}._-]+s (?=" MODEL_RE ")"), @""});
        r.push_back({rx(@"^(?:[^A-Za-z0-9]{1,40}?(?:的|の|의) ?|" LATINPOSS2_RE ")(?=[A-Za-z0-9])"), @""});
        r.push_back({rx(@"  +"), @" "});
    });
    return r;
}

void apply(NSMutableString *m, const std::vector<Rule> &rs) {
    for (auto &r : rs)
        if (r.re) [r.re replaceMatchesInString:m options:0 range:NSMakeRange(0, m.length) withTemplate:r.tpl];
}
}

// a line foundation cannot read (cut inside a character, a stray byte) is read with its bad bytes replaced; never
// handed back raw, unscrubbed
std::string scrub(const std::string &s) {
    NSMutableString *m = [ns(utf8Valid(s)) mutableCopy];
    if (!m) return "";
    apply(m, machineRules());
    apply(m, rules());
    return str(m);
}

// the name rules alone, without this mac's own: for the self-test
static NSString *nameOnly(NSMutableString *m) {
    static NSRegularExpression *trig = rx(@TRIG_RE), *keep = rx(@KEEP_RE), *roleOf = rx(@ROLEOF_RE), *product = rx(@PRODUCT_RE);
    if (trig && keep && [trig firstMatchInString:m options:0 range:NSMakeRange(0, m.length)]) {
        NSMutableArray<NSString *> *kept = [NSMutableArray new];
        for (NSTextCheckingResult *r in [keep matchesInString:m options:0 range:NSMakeRange(0, m.length)]) [kept addObject:[m substringWithRange:r.range]];
        if (kept.count) return [kept componentsJoinedByString:@" "];
    }
    NSTextCheckingResult *r = [roleOf firstMatchInString:m options:0 range:NSMakeRange(0, m.length)];
    if (r && [product firstMatchInString:m options:0 range:NSMakeRange(NSMaxRange(r.range), m.length - NSMaxRange(r.range))]) { // "câmera do " + the device's own rules
        NSString *rest = nameOnly([[m substringFromIndex:NSMaxRange(r.range)] mutableCopy]);
        if (rest.length) return [[m substringToIndex:NSMaxRange(r.range)] stringByAppendingString:rest];
    }
    apply(m, frontRules());
    apply(m, idRules());
    apply(m, nameRules());
    return [m stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
}

std::string scrubName(const std::string &s) {
    NSMutableString *m = [ns(utf8Valid(s)) mutableCopy];
    if (!m) return "";
    apply(m, machineRules());
    return str(nameOnly(m));
}

// each known name is held out of the running-text rules by a private-use mark while they run, then put back as its
// scrubName: so "câmera do studio display" is not cut by the rule for "iphone do alex"
static std::string scrubKnownWith(const std::string &s, std::vector<std::string> names, const std::vector<Rule> &mach) {
    NSMutableString *m = [ns(utf8Valid(s)) mutableCopy];
    if (!m) return "";
    std::sort(names.begin(), names.end(), [](const std::string &a, const std::string &b) { return a.size() > b.size(); }); // "iphone von alex kamera" before "iphone von alex"
    NSMutableArray<NSString *> *marks = [NSMutableArray new], *clean = [NSMutableArray new];
    for (auto &n : names) {
        NSString *raw = ns(utf8Valid(n));
        if (n.size() < 3 || !raw || marks.count >= 0x1000 || ![m containsString:raw]) continue;
        unichar u = 0xE000 + marks.count;
        NSString *mark = [NSString stringWithCharacters:&u length:1];
        [m replaceOccurrencesOfString:raw withString:mark options:0 range:NSMakeRange(0, m.length)];
        [marks addObject:mark];
        [clean addObject:ns(scrubName(n)) ?: @""];
    }
    // this mac's own first: the owner rules below take a possessive word, and "jane doe’s" cut to "jane" would no
    // longer be the full name
    apply(m, mach);
    // an owner right in front of a known name that is only part of a longer one ("jane’s airpods pro" in a line, "airpods
    // pro" listed: the mark hides the device word the front rules look for). in front of an apple or beats name: a
    // possessive word anywhere ("cannot open jane’s airpods" keeps "cannot open"), with one more capitalised word only
    // where a name starts (line start, after ": ", "-> ", "(", a quote: "mary ann’s"), and "janes " without an apostrophe
    // only there. in front of another listed name only where a name starts: "elgato’s cam link 4k" in a sentence is a
    // product. a cjk possessive with a short owner, cjk or latin, not a sentence ("无法打开设备的", "デバイスの")
    if (marks.count) {
        static NSRegularExpression *dev = rx(@"^(?:" MODEL_RE "|" BEATS_RE ")");
        NSMutableString *all = [NSMutableString new], *apple = [NSMutableString new], *other = [NSMutableString new];
        for (NSUInteger i = 0; i < marks.count; i++) {
            [all appendString:marks[i]];
            [[dev firstMatchInString:clean[i] options:0 range:NSMakeRange(0, clean[i].length)] ? apple : other appendString:marks[i]];
        }
        NSString *start = @START_RE;
        // a word in front of an owner there that starts a sentence, not a name ("cannot open jane’s airpods"). where a
        // name starts, 0.8.0's short list: a longer one took a name's own first word ("in ho’s airpods pro" kept "in").
        // inside a sentence also common title-case verbs ("cannot record jane’s" keeps "record"). a full stop only
        // after a title or an initial ("dr.", "st.", "j."): a sentence's end ("not now. jane’s") is no part of a name
        NSString *preStart = @"(?!(?:Cannot|Can" APOS_RE "t|Could|Unable|Failed|Open|Opening|Access|Use|Using|Connect|Connecting|The|A|An|Your|No|Not|With|For|From|To|On|Turn|Is|Was) )(?:(?:Dr|Mr|Mrs|Ms|Mx|St|Jr|Sr|\\p{Lu})\\.|[\\p{Lu}\\p{Lo}][\\p{L}\\p{M}-]*) ";
        NSString *pre = @"(?!(?:Cannot|Can" APOS_RE "t|Could|Unable|Failed|Open|Opening|Access|Use|Using|Connect|Connecting|The|A|An|Your|No|Not|With|For|From|To|On|Turn|Is|Was|Record|Recording|Start|Starting|Stop|Play|Playing|Find|Reach|Load|Read|Write|Select|Enable|Disable|Pair|Remove|Add|Reset|Configure|Initialize|Activate|Mount|Save|Run|Launch|Switch|Set|Disconnect|Capture|Stream|Show|Get|Allow|Pause|Resume|Lost|Busy|In|Device|This|That) )(?:(?:Dr|Mr|Mrs|Ms|Mx|St|Jr|Sr|\\p{Lu})\\.|[\\p{Lu}\\p{Lo}][\\p{L}\\p{M}-]*) ";
        NSString *part = @"(?:" PART_RE "|los|las) "; // "de", "van der", "de los" inside a name
        NSString *word = @"\\p{L}(?:[\\p{L}\\p{M}\\p{N}._-]|" APOS_RE "(?=\\p{L}{2}))*"; // o’brien too
        NSString *poss = @"(?:" APOS_RE "[sS]?|[sS]" APOS_RE ") ";
        std::vector<Rule> own;
        auto add = [&](NSString *chars, NSString *pat) { if (chars.length) own.push_back({rx([NSString stringWithFormat:@"%@(?=[%@])", pat, chars]), @""}); };
        // "apple’s" is no owner: the guard sits right before the owner's word, after the words in front of it
        add(apple, [NSString stringWithFormat:@"%@(?:%@|%@){0,3}(?!Apple" APOS_RE ")%@%@", start, part, preStart, word, poss]);
        add(apple, [NSString stringWithFormat:@"(?<![\\p{L}\\p{N}_" APOS_RE "])(?:%@){0,1}(?!Apple" APOS_RE ")%@%@", pre, word, poss]);
        add(apple, [NSString stringWithFormat:@"%@(?!(?:Access|Settings|Devices|Headphones|Speakers|Accessories|Options|Status|Glass|Is|Has|Was|Does|This|Its|His|Hers) )[\\p{Lu}\\p{Lo}][\\p{L}\\p{M}\\p{N}._-]*s ", start]);
        add(other, [NSString stringWithFormat:@"%@(?:%@|%@){0,3}%@%@", start, part, preStart, word, poss]);
        add(all, @START_MID_RE LATINPOSS2_RE);                // first: two words where a name starts ("jane smith的")
        add(all, @"(?:^|(?<=[\\s\\p{P}]))(?:(?![^\\s\\p{P}]*?(?:无法|無法|不能|无|設備|设备|裝置|装置|您|你|デバイス|この|その|あの|ません|기기|장치|당신|없))(?:[^\\s\\p{P}\\p{Co}A-Za-z0-9]|・){1,16}?(?:的|の|의) ?|" LATINPOSS_RE ")");
        (apply)(m, own); // in parentheses: not std::apply by argument lookup
    }
    apply(m, rules());
    for (NSUInteger i = 0; i < marks.count; i++) [m replaceOccurrencesOfString:marks[i] withString:clean[i] options:0 range:NSMakeRange(0, m.length)];
    return str(m);
}

std::string scrubKnown(const std::string &s, std::vector<std::string> names) { return scrubKnownWith(s, names, machineRules()); }

// --self-test: the rules alone (not this mac's own name) on names as macos makes them in a few languages
int scrubTest() {
    struct Case { const char *in, *want; bool name; };
    static const Case cases[] = {
        {"Alex's iPhone Camera", "iPhone Camera", true}, {"Alex Smith’s AirPods Pro", "AirPods Pro", true},
        {"Alexs iPad", "iPad", true}, {"James’ iPhone", "iPhone", true}, {"alex's iPhone", "iPhone", true},
        {"iPhone von Alex", "iPhone", true}, {"iPhone von alex", "iPhone", true}, {"MacBook Pro von Alex Müller", "MacBook Pro", true},
        {"Kamera von „iPhone von Alex“", "Kamera iPhone", true}, {"iPhone de Alex", "iPhone", true},
        {"iPhone d’Alex", "iPhone", true}, {"iPhone d'Émilie", "iPhone", true}, {"iPhone di Marco", "iPhone", true},
        {"iPad van Jan de Vries", "iPad", true}, {"iPhone de Ana de la Cruz", "iPhone", true}, {"Câmera do iPhone de Ana Souza", "Câmera iPhone", true},
        {"iPhone von Alex Kamera", "iPhone Kamera", true}, {"Microfone do MacBook Pro", "Microfone MacBook Pro", true},
        {"USB Video", "USB Video", true}, {"Cam Link 4K", "Cam Link 4K", true}, {"Elgato HD60 X", "Elgato HD60 X", true},
        {"FaceTime HD Camera", "FaceTime HD Camera", true}, {"MacBook Pro Microphone", "MacBook Pro Microphone", true},
        {"Mac mini", "Mac mini", true}, {"Studio Display Camera", "Studio Display Camera", true},
        {"UltraStudio Recorder 3G", "UltraStudio Recorder 3G", true}, {"Game Capture HD60 S+", "Game Capture HD60 S+", true},
        {"Alex iPhone", "iPhone", true}, {"Alex’ iPhone", "iPhone", true}, {"Alexin iPhone", "iPhone", true},
        {"Alex’in iPhone’u", "iPhone", true}, {"アレックスのiPhone", "iPhone", true}, {"iPhone (Alex)", "iPhone", true},
        {"iPhone d’alex", "iPhone", true}, {"alexs iPad", "iPad", true}, {"Apple TV von Alex", "Apple TV", true},
        {"iPhone 15 Pro Max de Alex", "iPhone 15 Pro Max", true}, {"iPhone von Max", "iPhone", true},
        {"Kamera von alex", "Kamera", true}, {"Caméra d’alex", "Caméra", true}, {"alexs Mac", "Mac", true}, {"alex's Mac", "Mac", true},
        {"Apple Cinema Display", "Apple Cinema Display", true}, {"Pro Display XDR", "Pro Display XDR", true},
        {"Built-in Retina Display", "Built-in Retina Display", true}, {"AVerMedia Live Gamer EXTREME 3", "AVerMedia Live Gamer EXTREME 3", true},
        // 0.6.1 review: owner in any script or case, plain mac, other makes' devices; and names that must stay usable
        {"Alexin iPhone Camera", "iPhone Camera", true}, {"アレックスのiPhoneのカメラ", "iPhone", true}, {"张伟的iPhone相机", "iPhone", true},
        {"Alex iPhone-kamera", "iPhone kamera", true}, {"iPhone (Алекс) Camera", "iPhone Camera", true}, {"ALEX'S IPHONE", "IPHONE", true},
        {"alex iphone", "iphone", true}, {"アレックスのMac", "Mac", true}, {"Alexin Mac", "Mac", true}, {"Mac (Alex)", "Mac", true},
        {"Alex Mac", "Mac", true}, {"张伟的Galaxy Buds", "Galaxy Buds", true}, {"알렉스의 Galaxy Buds", "Galaxy Buds", true},
        {"アレックスのWH-1000XM4", "WH-1000XM4", true}, {"JEAN’S BOSE QC35", "BOSE QC35", true}, {"Bose QC35 II von Alex", "Bose QC35 II", true},
        {"Câmera de “Alex”", "Câmera", true}, {"Samsung Q80 de la sala", "Samsung Q80", true}, {"iPhone von Alex (2)", "iPhone (2)", true},
        {"Alex’s iPhone Desk View Camera", "iPhone Desk View Camera", true}, {"Beats Fit Pro", "Beats Fit Pro", true},
        {"Alex’s Beats Flex", "Beats Flex", true}, {"Beats Studio Buds", "Beats Studio Buds", true},
        {"Câmera do Studio Display", "Câmera do Studio Display", true}, {"Cámara de Studio Display", "Cámara de Studio Display", true},
        {"Micrófono de Logitech BRIO", "Micrófono de Logitech BRIO", true}, {"Philips de Luxe 4K", "Philips de Luxe 4K", true},
        {"Studio Displayのカメラ", "Studio Displayのカメラ", true}, {"HDMI Capture for iPad Pro", "HDMI Capture for iPad Pro", true},
        {"Cam Link 4K (for Mac mini)", "Cam Link 4K (for Mac mini)", true}, {"MacroSilicon USB Video", "MacroSilicon USB Video", true},
        {"MACROSILICON USB VIDEO", "MACROSILICON USB VIDEO", true}, {"Kamera von Alex", "Kamera", true}, {"Câmera do João", "Câmera", true},
        {"Cámara de Ana Souza", "Cámara", true}, {"Mikrofon von Alex Müller", "Mikrofon", true}, {"Bose QC35 II von Alex 2", "Bose QC35 II", true},
        {"Cámara de Elgato Facecam", "Cámara de Elgato Facecam", true}, {"Câmera do LG UltraFine", "Câmera do LG UltraFine", true},
        {"source iPhone von Alex [avf #1a2b], system capture", "source iPhone [avf #1a2b], system capture", false},
        {"audio input Alex’s AirPods Pro, state 2 \"running\"", "audio input AirPods Pro, state 2 \"running\"", false},
        {"order input 1080p -> dither removal -> metalfx 3840×2160 -> screen", "order input 1080p -> dither removal -> metalfx 3840×2160 -> screen", false},
    };
    int bad = 0;
    for (auto *rs : {&machineRules(), &rules(), &nameRules()}) // a pattern that does not compile is left out silently in use
        for (auto &r : *rs) if (!r.re) { printf("FAIL a scrub rule does not compile\n"); bad++; }
    if (!rx(@TRIG_RE) || !rx(@KEEP_RE) || !rx(@ROLEOF_RE) || !rx(@PRODUCT_RE)) { printf("FAIL the device word rule does not compile\n"); bad++; }
    for (auto &c : cases) {
        NSMutableString *m = [@(c.in) mutableCopy];
        std::string got;
        if (c.name) got = str(nameOnly(m));
        else { apply(m, rules()); got = str([m stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]); }
        bool ok = got == c.want;
        bad += !ok;
        printf("%s scrub%s \"%s\" -> \"%s\"%s\n", ok ? "ok  " : "FAIL", c.name ? "Name" : "", c.in, got.c_str(), ok ? "" : (" (want \"" + std::string(c.want) + "\")").c_str());
    }
    // a line with a name known at report time (a log line, the last message, macos' error text) gets the name's own
    // rule, and the running-text rules leave the cleaned name alone
    struct Known { const char *in, *name, *want; };
    static const Known known[] = {
        {"source start: iPhone von alex, format default", "iPhone von alex", "source start: iPhone, format default"},
        {"last message: Alexin iPhone Camera was disconnected.", "Alexin iPhone Camera", "last message: iPhone Camera was disconnected."},
        {"last message: アレックスのiPhoneのカメラ was disconnected.", "アレックスのiPhoneのカメラ", "last message: iPhone was disconnected."},
        {"last message: 张伟的iPhone相机 was disconnected.", "张伟的iPhone相机", "last message: iPhone was disconnected."},
        {"last message: Alex iPhone-kamera was disconnected.", "Alex iPhone-kamera", "last message: iPhone kamera was disconnected."},
        {"last message: iPhone (Алекс) Camera was disconnected.", "iPhone (Алекс) Camera", "last message: iPhone Camera was disconnected."},
        {"last message: No picture from iPhone von alex (running).", "iPhone von alex", "last message: No picture from iPhone (running)."},
        {"last error: Câmera do Studio Display is in use", "Câmera do Studio Display", "last error: Câmera do Studio Display is in use"},
        {"avfoundation: audio from Alexin iPhone Microphone (chosen), device runs 48000 Hz 1 ch", "Alexin iPhone Microphone", "avfoundation: audio from iPhone Microphone (chosen), device runs 48000 Hz 1 ch"},
        {"sound no sound coming in (input: Alex’s AirPods Pro, chosen; output: Alex’s AirPods Pro)", "Alex’s AirPods Pro", "sound no sound coming in (input: AirPods Pro, chosen; output: AirPods Pro)"},
        {"sound in step with the picture (input: Alexin iPhone Microphone, auto: same name; output: MacBook Pro Speakers)", "Alexin iPhone Microphone", "sound in step with the picture (input: iPhone Microphone, auto: same name; output: MacBook Pro Speakers)"},
        {"avfoundation: USB Video started, 1920 × 1080 @ 60, audio from Alex’s AirPods Pro (auto: same id, of the ones alike by same name)", "Alex’s AirPods Pro", "avfoundation: USB Video started, 1920 × 1080 @ 60, audio from AirPods Pro (auto: same id, of the ones alike by same name)"},
        // audio > output: output-only names, invented
        {"sound in step with the picture (input: USB Video, auto: same name; output: Alex’s Desk Speakers, chosen)", "Alex’s Desk Speakers", "sound in step with the picture (input: USB Video, auto: same name; output: Desk Speakers, chosen)"},
        {"audio output chosen [#1a2b] -> Pat’s Headphones", "Pat’s Headphones", "audio output chosen [#1a2b] -> Headphones"},
        {"audio output chosen [#1a2b] -> not connected, plays on Lautsprecher von Jonas", "Lautsprecher von Jonas", "audio output chosen [#1a2b] -> not connected, plays on Lautsprecher"},
        {"   audio 48000 frames/s | peak out 0.5 | in step with the picture (output: Jonas HomePod, the chosen one is not connected)", "Jonas HomePod", "   audio 48000 frames/s | peak out 0.5 | in step with the picture (output: HomePod, the chosen one is not connected)"},
        {"audio output automatic -> Studio Monitors", "Studio Monitors", "audio output automatic -> Studio Monitors"},
        {"sound in step with the picture (output: Kopfhörer von jonas, chosen)", "Kopfhörer von jonas", "sound in step with the picture (output: Kopfhörer, chosen)"},
    };
    { // the running-text rules alone keep a lower-case owner: only the output's name in the list takes it out
        const char *in = "sound in step with the picture (output: Kopfhörer von jonas, chosen)";
        bool ok = scrub(in).find("jonas") != std::string::npos && scrubKnown(in, {"Kopfhörer von jonas"}).find("jonas") == std::string::npos;
        printf("%s scrubKnown: an output's name in the list is what cleans it\n", ok ? "ok  " : "FAIL");
        bad += !ok;
    }
    for (auto &c : known) {
        std::string got = scrubKnown(c.in, {c.name, "USB Video"});
        bool ok = got == c.want;
        bad += !ok;
        printf("%s scrubKnown \"%s\" -> \"%s\"%s\n", ok ? "ok  " : "FAIL", c.in, got.c_str(), ok ? "" : (" (want \"" + std::string(c.want) + "\")").c_str());
    }
    // an owner in front of (or behind) a listed name that is only part of the device's own: macos names earphones
    // "<first name>’s airpods pro", and a shorter name of another device can be in the list. invented names. the last
    // ones must come out as they went in: no personal name, nothing taken
    static const Known part[] = {
        {"sound in step with the picture (output: Jane’s AirPods Pro, chosen)", "AirPods Pro", "sound in step with the picture (output: AirPods Pro, chosen)"},
        {"   audio 48000 frames/s | in step (output: Jane's AirPods Pro)", "AirPods Pro", "   audio 48000 frames/s | in step (output: AirPods Pro)"},
        {"audio output chosen [#1a2b] -> Janes AirPods Pro", "AirPods Pro", "audio output chosen [#1a2b] -> AirPods Pro"},
        {"audio output chosen [#1a2b] -> Mary Ann’s AirPods", "AirPods", "audio output chosen [#1a2b] -> AirPods"},
        {"audio output chosen [#1a2b] -> James’ AirPods Max", "AirPods Max", "audio output chosen [#1a2b] -> AirPods Max"},
        {"audio output chosen [#1a2b] -> Алекс’s AirPods Pro", "AirPods Pro", "audio output chosen [#1a2b] -> AirPods Pro"},
        {"audio output chosen [#1a2b] -> 张伟的AirPods Pro", "AirPods Pro", "audio output chosen [#1a2b] -> AirPods Pro"},
        {"audio output chosen [#1a2b] -> 알렉스의 AirPods Pro", "AirPods Pro", "audio output chosen [#1a2b] -> AirPods Pro"},
        {"sound (output: Jane’s MacBook Pro Speakers)", "MacBook Pro Speakers", "sound (output: MacBook Pro)"}, // a listed apple name keeps its device words (as before)
        {"avfoundation: audio from Jane’s MacBook Pro Microphone (chosen)", "MacBook Pro Microphone", "avfoundation: audio from MacBook Pro Microphone (chosen)"},
        {"avfoundation: audio from Jane’s iPhone Microphone (chosen)", "iPhone Microphone", "avfoundation: audio from iPhone Microphone (chosen)"},
        {"source start: Jane’s iPhone Camera, format default", "iPhone Camera", "source start: iPhone Camera, format default"},
        {"sound (output: Jane’s Beats Studio Buds)", "Beats Studio Buds", "sound (output: Beats Studio Buds)"},
        {"sound (output: Janes Beats Flex)", "Beats Flex", "sound (output: Beats Flex)"},
        {"audio output chosen [#1a2b] -> Pat’s Desk Speakers", "Desk Speakers", "audio output chosen [#1a2b] -> Desk Speakers"},
        {"sound (output: AirPods Pro von Jane, chosen)", "AirPods Pro", "sound (output: AirPods Pro, chosen)"},
        {"sound (output: Bose Desk Speakers)", "Desk Speakers", "sound (output: Bose Desk Speakers)"},
        {"sound (input: USB Video, auto: same name; output: MacBook Pro Speakers)", "MacBook Pro Speakers", "sound (input: USB Video, auto: same name; output: MacBook Pro)"},
        {"audio output automatic -> Studio Monitors", "Studio Monitors", "audio output automatic -> Studio Monitors"},
        {"source start: Cam Link 4K (for Mac mini), format default", "Cam Link 4K (for Mac mini)", "source start: Cam Link 4K (for Mac mini), format default"},
        // every apostrophe look-alike, a latin owner before a cjk possessive, a katakana full name, o’brien
        {"sound (output: Jane´s AirPods Pro)", "AirPods Pro", "sound (output: AirPods Pro)"},
        {"sound (output: Jane‘s AirPods Pro)", "AirPods Pro", "sound (output: AirPods Pro)"},
        {"sound (output: Jane`s AirPods Pro)", "AirPods Pro", "sound (output: AirPods Pro)"},
        {"sound (output: Jane′s AirPods Pro)", "AirPods Pro", "sound (output: AirPods Pro)"},
        {"sound (output: Jane＇s AirPods Pro)", "AirPods Pro", "sound (output: AirPods Pro)"},
        {"sound (output: Jane的AirPods Pro)", "AirPods Pro", "sound (output: AirPods Pro)"},
        {"sound (output: JaneのAirPods Pro)", "AirPods Pro", "sound (output: AirPods Pro)"},
        {"sound (output: Jane의 AirPods Pro)", "AirPods Pro", "sound (output: AirPods Pro)"},
        {"sound (output: アレックス・スミスのAirPods Pro)", "AirPods Pro", "sound (output: AirPods Pro)"},
        {"sound (output: O’Brien’s AirPods Pro)", "AirPods Pro", "sound (output: AirPods Pro)"},
        {"last error: Cannot Open Jane’s AirPods Pro: busy", "AirPods Pro", "last error: Cannot Open AirPods Pro: busy"},
        // two words of an owner after an ordinary word, four where a name starts (particles too); a verb stays
        {"last error: Cannot Open Mary Ann’s AirPods Pro: busy", "AirPods Pro", "last error: Cannot Open AirPods Pro: busy"},
        {"the device Mary Ann’s AirPods Pro is busy", "AirPods Pro", "the device AirPods Pro is busy"},
        {"sound (output: Ana Maria de Souza’s AirPods Pro, chosen)", "AirPods Pro", "sound (output: AirPods Pro, chosen)"},
        {"audio output chosen [#1a2b] -> Mary Ann Lee Smith’s AirPods", "AirPods", "audio output chosen [#1a2b] -> AirPods"},
        {"last error: Cannot Record Jane’s AirPods Pro", "AirPods Pro", "last error: Cannot Record AirPods Pro"},
        // where a name starts its own first word goes too ("in" is no sentence's start there); "apple’s" is no owner even
        // after another word; a sentence's full stop is no abbreviation's; "dr." is
        {"sound (output: In Ho’s AirPods Pro, chosen)", "AirPods Pro", "sound (output: AirPods Pro, chosen)"},
        {"last error: Connected Apple’s AirPods Pro", "AirPods Pro", "last error: Connected Apple’s AirPods Pro"},
        {"last error: Capture Stopped. Mary Ann’s AirPods Pro Is In Use", "AirPods Pro", "last error: Capture Stopped. AirPods Pro Is In Use"},
        {"audio output chosen [#1a2b] -> Dr. Smith’s Bose QC35 II", "Bose QC35 II", "audio output chosen [#1a2b] -> Bose QC35 II"},
        {"last error: Not Now. Jane’s AirPods Pro", "AirPods Pro", "last error: Not Now. AirPods Pro"},
        // ordinary text in front of a listed name stays: a brand's possessive in a sentence, a title-case error, a cjk
        // sentence, a connection word before a cjk possessive
        {"the card Elgato’s Cam Link 4K entry", "Cam Link 4K", "the card Elgato’s Cam Link 4K entry"},
        {"last error: Cannot Access MacBook Pro Microphone", "MacBook Pro Microphone", "last error: Cannot Access MacBook Pro Microphone"},
        {"last error: 无法打开设备的AirPods Pro", "AirPods Pro", "last error: 无法打开设备的AirPods Pro"},
        {"last error: デバイスのAirPods Proは使用中です", "AirPods Pro", "last error: デバイスのAirPods Proは使用中です"},
        {"last error: 기기의 AirPods Pro를 사용할 수 없습니다", "AirPods Pro", "last error: 기기의 AirPods Pro를 사용할 수 없습니다"},
        {"sound (output: Bluetooth的AirPods Pro)", "AirPods Pro", "sound (output: Bluetooth的AirPods Pro)"},
    };
    for (auto &c : part) {
        std::string got = scrubKnown(c.in, {c.name, "USB Video"});
        bool ok = got == c.want;
        bad += !ok;
        printf("%s scrubKnown, a listed name inside a longer one: \"%s\" -> \"%s\"%s\n", ok ? "ok  " : "FAIL", c.in, got.c_str(), ok ? "" : (" (want \"" + std::string(c.want) + "\")").c_str());
    }
    { // a mac's or a phone's network name in running text loses the owner part; hyphenated device words stay
        bool ok = scrub("seen Janes-MacBook-Pro.local and Mary-Anns-iPad, Jane-Does-Mac-mini, janes-macbook-pro.local, Jane-Doe-MacBook-Air.local") == "seen MacBook-Pro.local and iPad, Mac-mini, macbook-pro.local, MacBook-Air.local"
                  && scrub("Built-in Retina Display, USB-C Digital AV Multiport Adapter, Wi-Fi, Made-for-iPad keyboard, Thunderbolt-3-Mac dock") == "Built-in Retina Display, USB-C Digital AV Multiport Adapter, Wi-Fi, Made-for-iPad keyboard, Thunderbolt-3-Mac dock";
        printf("%s scrub: a network name like Janes-MacBook-Pro.local keeps only the device part, other hyphenated names stay\n", ok ? "ok  " : "FAIL");
        bad += !ok;
    }
    { // two listed names joined by a cjk possessive: the first is a device, not an owner
        bool ok = scrubKnown("sound (output: Elgato HD60 X的Desk Speakers)", {"Elgato HD60 X", "Desk Speakers"}) == "sound (output: Elgato HD60 X的Desk Speakers)";
        printf("%s scrubKnown: a listed name before 的 / の / 의 and another listed name stays\n", ok ? "ok  " : "FAIL");
        bad += !ok;
    }
    { // a network name before a sentence's full stop goes too; one that runs on into a domain is not a sentence's end
        // a latin s-name before a full stop stays: "cases-iphone." reads the same as "janes-iphone."; a non-latin one goes
        bool ok = scrub("seen Mary-Anns-iPad. cannot reach Janes-MacBook-Pro. seen Алекс-MacBook-Pro. seen Beats-Janes-iPhone") == "seen Mary-Anns-iPad. cannot reach Janes-MacBook-Pro. seen MacBook-Pro. seen iPhone"
                  && scrub("see Made-for-iPad. and Thunderbolt-3-Mac. then iPad.com") == "see Made-for-iPad. and Thunderbolt-3-Mac. then iPad.com"
                  && scrub("seen AirPods-iPhone. and Wireless-Mac.") == "seen AirPods-iPhone. and Wireless-Mac."; // a product word is no owner
        printf("%s scrub: a network name at the end of a sentence: a non-latin owner goes, an s-name stays (a plural would read the same)\n", ok ? "ok  " : "FAIL");
        bad += !ok;
    }
    { // this mac's own names (made up here: "jane ann doe", /Users/jane, Janes-MacBook-Pro) run before the owner rules: an
      // owner rule that took only "ann doe’s" would leave "jane" where the full name was to go
        std::vector<Rule> mach = machineRulesOf(@"/Users/jane", @"Janes-MacBook-Pro.local", @"Jane Ann Doe");
        static const Known mine[] = {
            {"last error: Cannot Open Jane Ann Doe’s AirPods Pro: busy", "AirPods Pro", "last error: Cannot Open (name)’s AirPods Pro: busy"},
            {"last error: The device Jane Ann Doe’s MacBook Pro Microphone is busy", "MacBook Pro Microphone", "last error: The device (name)’s MacBook Pro Microphone is busy"},
            {"last error: Cannot Open Jane Ann Doe´s AirPods Pro: busy", "AirPods Pro", "last error: Cannot Open (name)´s AirPods Pro: busy"},
            {"saved in /Users/jane/Movies on Janes-MacBook-Pro.local", "Movies", "saved in ~/Movies on (host)"},
            {"sound (output: Jane Ann Doe的AirPods Pro)", "AirPods Pro", "sound (output: (name)的AirPods Pro)"},
        };
        for (auto &c : mine) {
            std::string got = scrubKnownWith(c.in, {c.name, "USB Video"}, mach);
            bool ok = got == c.want;
            bad += !ok;
            printf("%s scrubKnown, this mac's own name first: \"%s\" -> \"%s\"%s\n", ok ? "ok  " : "FAIL", c.in, got.c_str(), ok ? "" : (" (want \"" + std::string(c.want) + "\")").c_str());
        }
    }
    { // the same look-alikes and latin owners in a bare name (the devices section) and in running text
        struct C { const char *in, *want; bool name; } cs[] = {
            {"Jane´s Bose QC35 II", "Bose QC35 II", true}, {"Jane‘s Elgato HD60 X", "Elgato HD60 X", true}, {"Jane′s Desk Speakers", "Desk Speakers", true},
            {"Jane的Galaxy Buds2 Pro", "Galaxy Buds2 Pro", true}, {"JaneのWH-1000XM4", "WH-1000XM4", true}, {"Jane의 Galaxy Buds", "Galaxy Buds", true},
            {"Bluetooth的WH-1000XM4", "Bluetooth的WH-1000XM4", true},
            {"source Jane´s iPhone Camera, format default", "source iPhone Camera, format default", false}, {"source Jane的iPhone相机, format default", "source iPhone相机, format default", false}};
        bool ok = true;
        for (auto &c : cs) {
            std::string got = c.name ? scrubName(c.in) : scrub(c.in);
            if (got != c.want) { ok = false; printf("     got \"%s\" for \"%s\"\n", got.c_str(), c.in); }
        }
        printf("%s scrub: every apostrophe look-alike and a latin owner before 的 / の / 의 go in a bare name and in running text, a connection word stays\n", ok ? "ok  " : "FAIL");
        bad += !ok;
    }
    return bad;
}

std::string machine() {
    std::vector<std::string> v;
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    NSString *ver = info[@"CFBundleShortVersionString"], *bld = info[@"CFBundleVersion"], *bid = NSBundle.mainBundle.bundleIdentifier;
    if (!ver && !bld && !bid) v.push_back("version unknown (not run from the app bundle)");
    else v.push_back("meyra " + (ver ? str(ver) : "?") + " (build " + (bld ? str(bld) : "?") + "), bundle " + (bid ? str(bid) : "?"));
    v.push_back("macos " + str(NSProcessInfo.processInfo.operatingSystemVersionString));
    std::string l = "model " + sysStr("hw.model") + ", chip " + sysStr("machdep.cpu.brand_string");
    uint64_t mem = 0, p = 0, e = 0;
    if (sysInt("hw.memsize", mem)) l += ", memory " + std::to_string((mem + (1ull << 29)) >> 30) + " GB";
    if (sysInt("hw.perflevel0.physicalcpu", p)) {
        l += ", cores " + std::to_string(p) + " performance";
        if (sysInt("hw.perflevel1.physicalcpu", e)) l += " + " + std::to_string(e) + " efficiency";
    }
    v.push_back(l);
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    NSProcessInfo *pi = NSProcessInfo.processInfo;
    const char *th = "unknown";
    switch (pi.thermalState) {
    case NSProcessInfoThermalStateNominal: th = "nominal"; break;
    case NSProcessInfoThermalStateFair: th = "fair"; break;
    case NSProcessInfoThermalStateSerious: th = "serious"; break;
    case NSProcessInfoThermalStateCritical: th = "critical"; break;
    }
    v.push_back("gpu " + (dev ? str(dev.name) : std::string("none")) + ", thermal state " + th +
                ", low power mode " + (pi.lowPowerModeEnabled ? "on" : "off"));
    if (gSet.genDetail && *detail::note()) v.push_back(std::string("detail from the real frames: off on this mac, ") + detail::note()); // switched on, and refused
    if (gSet.genMulti && *framegen::multiLast()) v.push_back(std::string("every in-between: refused on this mac, ") + framegen::multiLast() + (*framegen::multiNote() ? "" : " (cleared since)")); // fixed texts, nothing to scrub
    if (framegen::multiParked()) v.push_back("every in-between: " + std::to_string(framegen::multiParked()) + " calls given up on, still running");
    if (framegen::available()) { // genFit: the limit a larger source is fitted to. numbers only
        fit::Limit l = framegen::limit();
        v.push_back("apple's interpolator takes up to " + std::to_string(l.dim) + " a side, " + std::to_string(l.px) + " pixels (" + framegen::limitHow()
                    + "), fit larger sources " + (gSet.genFit ? "on" : "off"));
    }
    return join(v);
}

static const char *authText(AVAuthorizationStatus s) {
    switch (s) {
    case AVAuthorizationStatusAuthorized: return "allowed";
    case AVAuthorizationStatusDenied: return "denied";
    case AVAuthorizationStatusRestricted: return "restricted";
    default: return "not asked yet";
    }
}

std::string access(bool commandLine) {
    std::vector<std::string> v;
    // only asks the state, never prompts
    v.push_back(std::string("camera ") + authText([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo]) + ", microphone " +
                authText([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]) +
                (commandLine ? " (from a terminal these are the terminal's, not meyra's)" : ""));
    // a changed or broken signature makes macos forget the camera permission, or refuse it silently
    std::string sig = "signature: not checked";
    SecStaticCodeRef code = NULL;
    NSURL *url = NSBundle.mainBundle.bundleURL;
    if (url && SecStaticCodeCreateWithPath((__bridge CFURLRef)url, kSecCSDefaultFlags, &code) == errSecSuccess && code) {
        OSStatus st = SecStaticCodeCheckValidity(code, kSecCSDefaultFlags, NULL);
        CFDictionaryRef info = NULL;
        std::string kind;
        if (SecCodeCopySigningInformation(code, kSecCSSigningInformation, &info) == errSecSuccess && info) {
            NSDictionary *d = (__bridge NSDictionary *)info;
            uint32_t flags = [d[(__bridge NSString *)kSecCodeInfoFlags] unsignedIntValue];
            kind = flags & kSecCodeSignatureAdhoc ? ", ad hoc (camera permission is asked again after every new build)" : d[(__bridge NSString *)kSecCodeInfoTeamIdentifier] ? ", developer certificate" : "";
            CFRelease(info);
        }
        if (st == errSecSuccess) sig = "signature valid" + kind;
        else {
            NSString *why = CFBridgingRelease(SecCopyErrorMessageString(st, NULL));
            sig = "signature does not verify (" + str(why ?: [NSString stringWithFormat:@"%d", (int)st]) + ")" + kind;
        }
        CFRelease(code);
    } else if (!url) sig = "signature: not run from the app bundle";
    v.push_back(sig);
    return join(v);
}

// colour > bt.709: macos 27 shows the itur_709 tag as gamma 2.4 (128 -> 121), read literally the profile's camera
// curve gives about 140. one pixel through colorsync on the cpu, only when asked (report, self-test)
int bt709MidGrey() {
    CGColorSpaceRef a = CGColorSpaceCreateWithName(kCGColorSpaceITUR_709), b = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    float in[4] = {128 / 255.0f, 128 / 255.0f, 128 / 255.0f, 1}, out[4] = {-1, -1, -1, 1};
    CGBitmapInfo bi = kCGImageAlphaNoneSkipLast | kCGBitmapFloatComponents | kCGBitmapByteOrder32Little;
    CGContextRef ca = a ? CGBitmapContextCreate(in, 1, 1, 32, 16, a, bi) : NULL, cb = b ? CGBitmapContextCreate(out, 1, 1, 32, 16, b, bi) : NULL;
    CGImageRef img = ca ? CGBitmapContextCreateImage(ca) : NULL;
    if (img && cb) CGContextDrawImage(cb, CGRectMake(0, 0, 1, 1), img);
    if (img) CGImageRelease(img);
    if (ca) CGContextRelease(ca);
    if (cb) CGContextRelease(cb);
    if (a) CGColorSpaceRelease(a);
    if (b) CGColorSpaceRelease(b);
    return out[1] >= 0 && out[1] <= 1 ? (int)lround(out[1] * 255) : -1;
}

std::string displays(NSScreen *windowScreen) {
    std::vector<std::string> v;
    for (NSScreen *s in NSScreen.screens) {
        CGDirectDisplayID did = [s.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
        double scale = s.backingScaleFactor, w = s.frame.size.width, h = s.frame.size.height;
        double cur = 0;
        if (CGDisplayModeRef m = CGDisplayCopyDisplayMode(did)) {
            cur = CGDisplayModeGetRefreshRate(m);
            CFRelease(m);
        }
        double mx = (double)s.maximumFramesPerSecond;
        std::string rate = cur > 0 ? hz(cur) + " Hz" : hz(mx) + " Hz (from max, current unknown)";
        double lo = s.minimumRefreshInterval, hi = s.maximumRefreshInterval;
        std::string vrr = "no";
        if (lo > 0 && hi - lo > 0.002) vrr = "yes, " + hz(1 / hi) + "-" + hz(1 / lo) + " Hz";
        std::string l = scrubName(str(s.localizedName)) + ": " + hz(w) + "x" + hz(h) + " pt, " + hz(w * scale) + "x" + hz(h * scale) +
                        " px, scale " + hz(scale) + ", refresh " + rate + ", max " + hz(mx) + " Hz, variable refresh " + vrr +
                        (CGDisplayIsBuiltin(did) ? ", built-in" : ", external") + (CGDisplayIsMain(did) ? ", main" : "");
        if (windowScreen && s == windowScreen) l += " <- window";
        v.push_back(l);
    }
    if (v.empty()) v.push_back("(no screens)");
    int g = bt709MidGrey();
    v.push_back(g < 0 ? "colour: bt.709 mid grey unknown" : "colour: bt.709 shows mid grey 128 as " + std::to_string(g) + " on srgb" +
                (g >= 119 && g <= 123 ? " (tv curve, gamma 2.4)" : g >= 135 ? " (lighter, camera curve)" : ""));
    return join(v);
}

static std::string valueText(id o) {
    if ([o isKindOfClass:NSNumber.class]) {
        if (CFGetTypeID((__bridge CFTypeRef)o) == CFBooleanGetTypeID()) return [o boolValue] ? "true" : "false";
        return str([o stringValue]);
    }
    if ([o isKindOfClass:NSString.class]) {
        NSString *t = o;
        if ([t containsString:@"/"]) t = t.lastPathComponent;
        return scrub(str(t));
    }
    if ([o isKindOfClass:NSDictionary.class]) return "(dictionary, " + std::to_string([o count]) + " entries)";
    if ([o isKindOfClass:NSArray.class]) return "(array, " + std::to_string([o count]) + " entries)";
    if ([o isKindOfClass:NSData.class]) return "(data, " + std::to_string([o length]) + " bytes)";
    return scrub(str([o description]));
}

static bool skipKey(NSString *k) { return [k hasPrefix:@"NS"] || [k hasPrefix:@"Apple"] || [k hasPrefix:@"com.apple"]; }

// a saved value that is what meyra uses anyway. most settings have no registered default: missing reads as 0, no or
// "", so a preset that writes them all off is not a change. a few count as something else when missing, and some
// change things by being there at all: those are always listed
static bool atDefault(NSString *k, id o, NSDictionary *reg) {
    static NSDictionary *implied = @{@"genFloor": @12, @"rateSnap": @0.1, @"drawables": @3, @"sideDim": @0.7, @"sideBlur": @1, @"sideSmooth": @200,
                                     @"stretchCentre": @0.3, @"recMaxHeight": @1080, @"recKeepSeconds": @30};
    static NSSet *present = [NSSet setWithArray:@[@"avfOut", @"avfReapply", @"chain", @"drain", @"enhanceAhead", @"genSpinWait", @"holdMargin",
                                                  @"snapFrames", @"stageTimes", @"gameModeOff", @"replayJitterSeed"]];
    id def = reg[k];
    if (!def) {
        if ([present containsObject:k]) return false;
        def = implied[k];
    }
    if ([o isKindOfClass:NSNumber.class]) { // a float saved as 0.6f is not equal to the double 0.6
        if (def && ![def isKindOfClass:NSNumber.class]) return false;
        double v = [o doubleValue], dv = def ? [def doubleValue] : 0;
        return fabs(v - dv) <= 1e-5 * fmax(1, fabs(dv));
    }
    if ([o isKindOfClass:NSString.class]) return def ? [o isEqual:def] : [o length] == 0;
    return def && [o isEqual:def];
}

// one entry of a per-source dictionary: its id as far as it may be shown, and the short hash that tells two apart
static std::string entryLabel(const std::string &key, const std::string &id) {
    std::string k = shortId(id);
    return key + "[" + (k.empty() ? "" : k + " ") + idHash(id) + "]";
}

// a command-line value as the report shows it. an output's uid only as its hash, also where "--set audioOut=…" and
// "--command audioout:…" land in the argument domain ("-set", "-command")
static std::string argText(NSString *k, id o) {
    NSString *t = [o isKindOfClass:NSString.class] ? o : nil;
    if ([k isEqual:@"audioOut"]) return outLabel(t ? str(t) : "");
    if ([k isEqual:@"-set"] && [t hasPrefix:@"audioOut="]) return "audioOut=" + outLabel(str([t substringFromIndex:9]));
    if ([k isEqual:@"-command"] && [t hasPrefix:@"audioout:"]) return "audioout:" + outLabel(str([t substringFromIndex:9]));
    return valueText(o);
}

bool secondLine(const std::string &l) {
    for (const char *p : {"t ", "   ", "extras:", "speed:"}) if (!l.rfind(p, 0)) return true;
    return false;
}

int settingsTest() {
    int bad = 0;
    auto check = [&](const char *what, bool ok) { printf("%s %s\n", ok ? "ok  " : "FAIL", what); bad += !ok; };
    NSDictionary *reg = @{@"sharpen": @0.6, @"deband": @YES, @"gameMode": @YES};
    check("settings: sharpen saved as a float 0.6 is the default", atDefault(@"sharpen", @(0.6f), reg));
    check("settings: deband off is a change", !atDefault(@"deband", @NO, reg));
    check("settings: genShift off with no registered default is not a change", atDefault(@"genShift", @NO, reg));
    check("settings: rate 0 is not a change, rate 2 is", atDefault(@"rate", @0, reg) && !atDefault(@"rate", @2, reg));
    check("settings: rateSnap 0.1 is not a change, 0.2 is", atDefault(@"rateSnap", @(0.1f), reg) && !atDefault(@"rateSnap", @0.2, reg));
    check("settings: avfReapply off is listed (being there changes it)", !atDefault(@"avfReapply", @NO, reg));
    check("settings: drawables 3 is not a change", atDefault(@"drawables", @3, reg));
    check("settings: rateCatchUp and rateYield on are changes, off are not", !atDefault(@"rateCatchUp", @YES, reg) && !atDefault(@"rateYield", @YES, reg) &&
          atDefault(@"rateCatchUp", @NO, reg) && atDefault(@"rateYield", @NO, reg));
    check("settings: ratePhase on is a change, off is not", !atDefault(@"ratePhase", @YES, reg) && atDefault(@"ratePhase", @NO, reg));
    check("settings: audioFollow on is a change, off is not", !atDefault(@"audioFollow", @YES, reg) && atDefault(@"audioFollow", @NO, reg));
    check("settings: audioCushion 2 is a change, 0 is not", !atDefault(@"audioCushion", @2, reg) && atDefault(@"audioCushion", @0, reg));
    check("settings: rtCapture on is a change, off is not", !atDefault(@"rtCapture", @YES, reg) && atDefault(@"rtCapture", @NO, reg));
    check("settings: chromaReal and chromaLuma on are changes, off are not", !atDefault(@"chromaReal", @YES, reg) && !atDefault(@"chromaLuma", @YES, reg) &&
          atDefault(@"chromaReal", @NO, reg) && atDefault(@"chromaLuma", @NO, reg));
    check("settings: a dictionary is listed", !atDefault(@"formats", @{@"avf:x": @"1"}, reg));
    check("settings: two sources with the same short id get two labels",
          entryLabel("audioInputs", "avf:4F2B8D10-3A6C-4E97-B5D1-8C0E6A29F347") != entryLabel("audioInputs", "avf:5A3E9C21-7B40-4D8E-A1F6-3C9B0E7D2A15"));
    { // audio > output's uid: never in the report, whatever its shape (invented ids)
        bool ok = outLabel("") == "automatic";
        for (const char *u : {"AppleUSBAudioEngine:Acme:Desk Speakers:1a2b3c4d:1", "0A-1B-2C-3D-4E-5F:output", "TestMonitorDevice", "AirPlay:3c2e9a7b5d41"}) {
            std::string l = outLabel(u);
            ok = ok && l.rfind("(a chosen output #", 0) == 0 && l.find("Acme") == std::string::npos && l.find("1a2b3c4d") == std::string::npos &&
                 l.find("0A-1B") == std::string::npos && l.find("Test") == std::string::npos && l.find("AirPlay") == std::string::npos && l.find("3c2e") == std::string::npos;
        }
        check("settings: a chosen audio output shows as its hash only", ok && outLabel("TestMonitorDevice") != outLabel("TestOctoDevice"));
        NSString *u = @"AppleUSBAudioEngine:Acme:Desk Speakers:1a2b3c4d:1";
        std::string a = argText(@"audioOut", u), b = argText(@"-set", [@"audioOut=" stringByAppendingString:u]), c = argText(@"-command", [@"audioout:" stringByAppendingString:u]);
        bool none = true;
        for (auto &x : {a, b, c}) none = none && x.find("Acme") == std::string::npos && x.find("1a2b3c4d") == std::string::npos && x.find("(a chosen output #") != std::string::npos;
        check("command line: -audioOut, --set audioOut=, --command audioout: show the uid as its hash only", none && b.rfind("audioOut=", 0) == 0 && c.rfind("audioout:", 0) == 0);
        check("command line: other values as before", argText(@"-command", @"overlay") == "overlay" && argText(@"-set", @"audioVol=0.5") == "audioVol=0.5");
    }
    check("settings: a uvc source's label shows usb vendor:product", entryLabel("formats", "avf:0x3a9e40c345f2131").rfind("formats[avf usb 345f:2131 #", 0) == 0);
    return bad;
}

std::string settings() {
    std::vector<std::string> v;
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSString *bid = NSBundle.mainBundle.bundleIdentifier;
    NSDictionary *saved = bid ? [d persistentDomainForName:bid] : nil;
    NSDictionary *reg = [d volatileDomainForName:NSRegistrationDomain];
    NSArray *idDicts = @[@"formats", @"audioInputs", @"layouts", @"chromaSites"];
    if (!saved) v.push_back("(no saved settings)");
    else {
        for (NSString *k in [saved.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
            id o = saved[k];
            if (skipKey(k) || atDefault(k, o, reg)) continue;
            if ([k isEqual:@"muteOutput"] || [k isEqual:@"frameLog"]) continue; // saved by 0.6.0, no effect since: command line only
            if ([k isEqual:@"chromaCb"] || [k isEqual:@"chromaCr"]) continue; // not read when saved: colour position is per source (chromaSites)
            std::string key = str(k);
            if ([k hasPrefix:@"customPreset"]) v.push_back(key + " = (saved)");
            else if ([idDicts containsObject:k] && [o isKindOfClass:NSDictionary.class]) {
                NSDictionary *sub = o;
                if (!sub.count) v.push_back(key + " = (dictionary, 0 entries)");
                for (NSString *sk in [sub.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
                    id sv = sub[sk];
                    std::string t;
                    if ([k isEqual:@"audioInputs"])
                        t = ([sv isEqual:@"auto"] || [sv isEqual:@"none"]) ? str(sv) : "(a chosen input)";
                    else t = valueText(sv);
                    v.push_back(entryLabel(key, str(sk)) + " = " + t);
                }
            }
            else if ([k isEqual:@"source"] && [o isKindOfClass:NSString.class]) v.push_back(key + " = " + shortId(str(o)));
            else if ([k isEqual:@"sourceName"] && [o isKindOfClass:NSString.class]) v.push_back(key + " = " + scrubName(str(o)));
            else if ([k isEqual:@"audioOut"]) v.push_back(key + " = " + outLabel([o isKindOfClass:NSString.class] ? str(o) : ""));
            else v.push_back(key + " = " + valueText(o));
        }
        if (v.empty()) v.push_back("(all settings at default)");
    }
    NSDictionary *args = [d volatileDomainForName:NSArgumentDomain];
    for (NSString *k in [args.allKeys sortedArrayUsingSelector:@selector(compare:)])
        if (!skipKey(k)) v.push_back(str(k) + " = " + argText(k, args[k]) + ([k isEqual:@"assume30"] || [k isEqual:@"repeatAlt"] || [k isEqual:@"genAhead"] || ([k hasPrefix:@"ahead"] && ![k isEqual:@"aheadRefreshes"]) ? " (command line: not read, a session switch is set from the menu)" : " (command line, this run only)"));
    // switches for this session only, never saved: on here, or the report would not say so
    if (gSet.assume30) v.push_back("assume30 = on (this session only)");
    if (gSet.repeatAlt) v.push_back("repeatAlt = on (this session only)");
    if (gSet.genAhead) v.push_back(std::string("genAhead = on (this session only): motion ") + (gSet.aheadField == 1 ? "smoothed" : gSet.aheadField == 2 ? "smoothed where sure" : "as found") + ", " + std::to_string(gSet.aheadStep.load()) + " % of the step, brake " + (gSet.aheadBrake == 2 ? "strong" : gSet.aheadBrake == 1 ? "soft" : "off") + ", holes " + (gSet.aheadHoles == 2 ? "blended" : gSet.aheadHoles == 1 ? "keep the real frame" : "stretched")
                                   + ", keep the guess " + (gSet.aheadKeep ? "on" : "off") + ", change of motion " + (gSet.aheadAccel ? "on" : "off") + ", real frame at a change " + (gSet.aheadTurn ? "on" : "off"));
    return join(v);
}

}
