#import "NitomMediaCachePolicy.h"
#import "NitomPlaybackPolicy.h"
#import <CommonCrypto/CommonDigest.h>

static BOOL NitomCacheMatch(NSString *value, NSString *pattern)
{
  return [value rangeOfString:pattern options:NSRegularExpressionSearch].location != NSNotFound;
}

static NSString *NitomCacheOrigin(NSURLComponents *value)
{
  if (!value.scheme || !value.host || value.user || value.password || value.fragment) { return nil; }
  return [NSString stringWithFormat:@"%@://%@:%ld", value.scheme.lowercaseString, value.host.lowercaseString,
          (long)(value.port ? value.port.integerValue : [value.scheme.lowercaseString isEqual:@"https"] ? 443 : 80)];
}

NSURL *NitomCacheRemoteURL(NSDictionary *source, NSURL *parent, NSString *reference)
{
  if (![reference isKindOfClass:NSString.class] || reference.length == 0 || reference.length > 8192 ||
      [reference rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) { return nil; }
  NSURL *root = NitomPlaybackURL(source, NULL);
  if (!root) { return nil; }
  NSURL *resolved = [NSURL URLWithString:reference relativeToURL:parent].absoluteURL;
  if (!resolved) { return nil; }
  NSURLComponents *url = [NSURLComponents componentsWithURL:resolved resolvingAgainstBaseURL:YES];
  NSURLComponents *gateway = [NSURLComponents componentsWithURL:root resolvingAgainstBaseURL:NO];
  NSURLComponents *media = [NSURLComponents componentsWithString:source[@"mediaOrigin"]];
  if (!url || !NitomCacheOrigin(url) || ![url.percentEncodedPath isEqual:url.path] ||
      [url.path containsString:@"\\"] || [url.path containsString:@"//"]) { return nil; }
  // Resolve ordinary ../ references first; allow crossing versions only inside this item's canonical scope.
  NSString *path = url.URL.URLByStandardizingPath.path;
  if (![path isEqual:url.path]) { url.path = path; }
  NSString *scope = [NSString stringWithFormat:@"/%@/%@/", [source[@"kind"] isEqual:@"reel"] ? @"r" : @"t", source[@"id"]];
  BOOL playlist = [path hasSuffix:@".m3u8"];
  NSString *gatewayScope = [@"/_media" stringByAppendingString:scope];
  NSString *localScope = [@"/_local/media" stringByAppendingString:scope];
  BOOL throughGateway = [path hasPrefix:gatewayScope];
  BOOL local = [path hasPrefix:localScope];
  NSString *expectedOrigin = throughGateway ? NitomCacheOrigin(gateway) : NitomCacheOrigin(media);
  NSString *prefix = throughGateway ? gatewayScope : local ? localScope : scope;
  if (![NitomCacheOrigin(url) isEqual:expectedOrigin] || ![path hasPrefix:prefix] ||
      (playlist && !throughGateway) || (throughGateway && !playlist) ||
      !NitomCacheMatch([path substringFromIndex:prefix.length], @"^v[1-9][0-9]*/[A-Za-z0-9_./-]+$") ||
      [path containsString:@"/../"] || [path containsString:@"/./"]) { return nil; }
  // Non-verify parameters are unsupported on child objects. This keeps hidden credentials out of templates.
  NSMutableArray<NSURLQueryItem *> *query = [NSMutableArray new];
  for (NSURLQueryItem *item in url.queryItems) {
    if (![item.name isEqual:@"verify"]) {
      if (![url.path isEqual:gateway.path] || ![@[@"quality", @"audio"] containsObject:item.name] ||
          !NitomCacheMatch(item.value ?: @"", @"^[A-Za-z0-9_-]{1,32}$")) { return nil; }
      [query addObject:item];
    }
  }
  [query addObject:[NSURLQueryItem queryItemWithName:@"verify" value:source[@"tokenValue"]]];
  url.queryItems = query;
  return url.URL;
}

NSString *NitomCacheKey(NSString *owner, NSURL *url)
{
  NSURLComponents *value = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
  NSMutableArray *query = [NSMutableArray new];
  for (NSURLQueryItem *item in value.queryItems) { if (![item.name isEqual:@"verify"]) { [query addObject:item]; } }
  value.queryItems = query.count ? query : nil;
  NSData *data = [[NSString stringWithFormat:@"%@\n%@", owner, value.string] dataUsingEncoding:NSUTF8StringEncoding];
  unsigned char digest[CC_SHA256_DIGEST_LENGTH]; CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
  NSMutableString *result = [NSMutableString new];
  for (NSUInteger i = 0; i < sizeof(digest); ++i) { [result appendFormat:@"%02x", digest[i]]; }
  return result;
}

BOOL NitomCacheGrantIsCurrent(NSDictionary *source, NSDate *now)
{
  if (!NitomPlaybackURL(source, NULL)) { return NO; }
  NSISO8601DateFormatter *format = [NSISO8601DateFormatter new];
  format.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
  NSDate *expiry = [format dateFromString:source[@"tokenExpiresAt"]];
  if (!expiry) { format.formatOptions = NSISO8601DateFormatWithInternetDateTime; expiry = [format dateFromString:source[@"tokenExpiresAt"]]; }
  return expiry && [expiry compare:now] == NSOrderedDescending;
}

NSString *NitomCacheTransformPlaylist(NSString *text, NSDictionary *source, NSURL *parent,
                                    NSString *(^transform)(NSURL *remote))
{
  if (![text hasPrefix:@"#EXTM3U"] || text.length > 1024 * 1024 || !transform) { return nil; }
  NSRegularExpression *attribute = [NSRegularExpression regularExpressionWithPattern:@"URI=\"([^\"]+)\"" options:0 error:nil];
  NSMutableArray *lines = [NSMutableArray new];
  NSArray<NSString *> *original = [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
  if (original.count > 16384) { return nil; }
  NSUInteger serialized = 0;
  for (NSString *raw in original) {
    NSString *line = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (line.length && ![line hasPrefix:@"#"]) {
      NSURL *remote = NitomCacheRemoteURL(source, parent, line);
      line = remote ? transform(remote) : nil;
      if (!line) { return nil; }
    } else if ([line containsString:@"URI="]) {
      NSArray<NSTextCheckingResult *> *matches = [attribute matchesInString:line options:0 range:NSMakeRange(0, line.length)];
      if (matches.count == 0) { return nil; }
      NSMutableString *updated = [line mutableCopy];
      for (NSTextCheckingResult *match in matches.reverseObjectEnumerator) {
        NSURL *remote = NitomCacheRemoteURL(source, parent, [line substringWithRange:[match rangeAtIndex:1]]);
        NSString *replacement = remote ? transform(remote) : nil;
        if (!replacement) { return nil; }
        [updated replaceCharactersInRange:[match rangeAtIndex:1] withString:replacement];
      }
      line = updated;
    }
    serialized += line.length + 1;
    if (serialized > 2 * 1024 * 1024) { return nil; }
    [lines addObject:line];
  }
  return [lines componentsJoinedByString:@"\n"];
}

NSString *NitomCacheFilterVideoPlaylist(NSString *text, NSDictionary *source)
{
  BOOL videoOnly = [source[@"_videoOnly"] boolValue];
  double cap = [source[@"maxVideoHeight"] doubleValue];
  if (!text || (!videoOnly && cap <= 0)) { return text; }
  NSArray<NSString *> *lines = [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
  if (lines.count > 16384) { return nil; }
  NSMutableArray<NSString *> *result = [NSMutableArray new]; BOOL master = NO; NSUInteger variants = 0;
  NSRegularExpression *resolution = [NSRegularExpression regularExpressionWithPattern:@"(?:^|,)RESOLUTION=([0-9]+)x([0-9]+)(?:,|$)" options:0 error:nil];
  NSRegularExpression *audio = [NSRegularExpression regularExpressionWithPattern:@",?AUDIO=\"[^\"]+\"" options:0 error:nil];
  NSRegularExpression *codecs = [NSRegularExpression regularExpressionWithPattern:@"CODECS=\"([^\"]+)\"" options:0 error:nil];
  for (NSUInteger i = 0; i < lines.count; ++i) {
    NSString *line = lines[i];
    if (videoOnly && [line hasPrefix:@"#EXT-X-MEDIA:"] && [line containsString:@"TYPE=AUDIO"]) { continue; }
    if ([line hasPrefix:@"#EXT-X-STREAM-INF:"]) {
      master = YES;
      if (i + 1 >= lines.count || [lines[i + 1] hasPrefix:@"#"]) { return nil; }
      NSString *attributes = [line substringFromIndex:[@"#EXT-X-STREAM-INF:" length]];
      NSTextCheckingResult *size = [resolution firstMatchInString:attributes options:0 range:NSMakeRange(0, attributes.length)];
      if (!size && videoOnly) { ++i; continue; }
      double dimension = size ? [[attributes substringWithRange:[size rangeAtIndex:[source[@"kind"] isEqual:@"reel"] ? 1 : 2]] doubleValue] : 0;
      if (cap > 0 && dimension > cap) { ++i; continue; }
      if (videoOnly) {
        attributes = [audio stringByReplacingMatchesInString:attributes options:0 range:NSMakeRange(0, attributes.length) withTemplate:@""];
        NSTextCheckingResult *codec = [codecs firstMatchInString:attributes options:0 range:NSMakeRange(0, attributes.length)];
        if (codec) {
          NSMutableArray *video = [NSMutableArray new];
          for (NSString *value in [[attributes substringWithRange:[codec rangeAtIndex:1]] componentsSeparatedByString:@","]) {
            if ([value hasPrefix:@"avc1."] || [value hasPrefix:@"hvc1."] || [value hasPrefix:@"hev1."]) { [video addObject:value]; }
          }
          if (!video.count) { ++i; continue; }
          NSMutableString *updated = [attributes mutableCopy];
          [updated replaceCharactersInRange:[codec rangeAtIndex:1] withString:[video componentsJoinedByString:@","]]; attributes = updated;
        }
      }
      ++variants; [result addObject:[@"#EXT-X-STREAM-INF:" stringByAppendingString:attributes]];
      [result addObject:lines[++i]];
    } else if (videoOnly && ([line hasPrefix:@"#EXT-X-I-FRAME-STREAM-INF:"] || [line hasPrefix:@"#EXT-X-SESSION-KEY:"])) {
      // No unfiltered alternative master or encrypted-session transport in the approved clear HLS pipeline.
      continue;
    } else { [result addObject:line]; }
  }
  return master && !variants ? nil : [result componentsJoinedByString:@"\n"];
}

static BOOL NitomCacheInteger(NSString *text, unsigned long long *value)
{
  if (!NitomCacheMatch(text, @"^[0-9]{1,19}$")) { return NO; }
  NSScanner *scanner = [NSScanner scannerWithString:text];
  return [scanner scanUnsignedLongLong:value] && scanner.isAtEnd;
}

BOOL NitomCacheByteRange(NSString *range, unsigned long long size, unsigned long long *offset, unsigned long long *length)
{
  if (!size) { return NO; }
  if (!range.length) { *offset = 0; *length = size; return YES; }
  if (!NitomCacheMatch(range, @"^bytes=[0-9]*-[0-9]*$")) { return NO; }
  NSArray<NSString *> *parts = [[range substringFromIndex:6] componentsSeparatedByString:@"-"];
  unsigned long long first = 0, last = 0;
  if (!parts[0].length) {
    if (!NitomCacheInteger(parts[1], &last) || !last) { return NO; }
    *length = MIN(last, size); *offset = size - *length; return YES;
  }
  if (!NitomCacheInteger(parts[0], &first) || first >= size) { return NO; }
  if (parts[1].length) {
    if (!NitomCacheInteger(parts[1], &last) || last < first) { return NO; }
    last = MIN(last, size - 1);
  } else { last = size - 1; }
  *offset = first; *length = last - first + 1; return YES;
}
