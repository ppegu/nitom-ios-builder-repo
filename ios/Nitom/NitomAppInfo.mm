#import "NitomAppInfo.h"

#import <SystemConfiguration/SystemConfiguration.h>
#import <TargetConditionals.h>
#import <netinet/in.h>
#import <sys/sysctl.h>

@implementation NitomAppInfo
RCT_EXPORT_MODULE(NitomAppInfo)
+ (BOOL)requiresMainQueueSetup { return NO; }

- (NSDictionary *)getAppInfo
{
  NSDictionary *info = NSBundle.mainBundle.infoDictionary;
  NSString *model = nil;
#if TARGET_OS_SIMULATOR
  model = NSProcessInfo.processInfo.environment[@"SIMULATOR_MODEL_IDENTIFIER"];
#endif
  if (model.length == 0) {
    size_t size = 0;
    if (sysctlbyname("hw.machine", NULL, &size, NULL, 0) == 0 && size > 0) {
      NSMutableData *data = [NSMutableData dataWithLength:size];
      if (sysctlbyname("hw.machine", data.mutableBytes, &size, NULL, 0) == 0) {
        model = [NSString stringWithUTF8String:(const char *)data.bytes];
      }
    }
  }
  return @{
    @"versionName": info[@"CFBundleShortVersionString"] ?: @"0.0.0",
    @"versionCode": @([info[@"CFBundleVersion"] doubleValue]),
    @"manufacturer": @"Apple",
    @"model": model ?: @"iPhone",
    @"isEmulator": @(TARGET_OS_SIMULATOR != 0),
  };
}

- (NSArray<NSString *> *)getLocales { return NSLocale.preferredLanguages; }

- (NSString *)getApiBaseUrl
{
  id value = NSBundle.mainBundle.infoDictionary[@"NITOM_API_BASE_URL"];
  if (![value isKindOfClass:NSString.class] || [value containsString:@"$("]) { return @""; }
  return [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

- (NSString *)getNetworkType
{
  struct sockaddr_in address = {};
  address.sin_len = sizeof(address);
  address.sin_family = AF_INET;
  SCNetworkReachabilityRef reachability = SCNetworkReachabilityCreateWithAddress(NULL, (const struct sockaddr *)&address);
  if (reachability == NULL) { return @"unknown"; }
  SCNetworkReachabilityFlags flags = 0;
  BOOL available = SCNetworkReachabilityGetFlags(reachability, &flags);
  CFRelease(reachability);
  if (!available) { return @"unknown"; }
  if (!(flags & kSCNetworkReachabilityFlagsReachable) || (flags & kSCNetworkReachabilityFlagsConnectionRequired)) { return @"none"; }
  return (flags & kSCNetworkReachabilityFlagsIsWWAN) ? @"cellular" : @"wifi";
}

- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:(const facebook::react::ObjCTurboModule::InitParams &)params
{
  return std::make_shared<facebook::react::NativeAppInfoSpecJSI>(params);
}
@end
