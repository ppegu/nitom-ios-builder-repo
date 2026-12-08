#import "NitomGoogleSignIn.h"

#import <GoogleSignIn/GoogleSignIn.h>
#import <React/RCTUtils.h>
#import <UIKit/UIKit.h>

static NSDictionary *NitomGoogleResult(NSString *status, NSString *token, NSString *email, NSString *name, NSString *message)
{
  return @{@"status": status, @"idToken": token ?: NSNull.null, @"email": email ?: NSNull.null,
           @"displayName": name ?: NSNull.null, @"message": message ?: NSNull.null};
}

static NSString *NitomGoogleSetting(NSString *key)
{
  id value = NSBundle.mainBundle.infoDictionary[key];
  if (![value isKindOfClass:NSString.class] || [value containsString:@"$("]) { return @""; }
  return [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static BOOL NitomGoogleConfigured(void)
{
  NSString *client = NitomGoogleSetting(@"GIDClientID");
  NSString *server = NitomGoogleSetting(@"GIDServerClientID");
  if (![client hasSuffix:@".apps.googleusercontent.com"] || ![server hasSuffix:@".apps.googleusercontent.com"]) { return NO; }
  NSString *scheme = [[[client componentsSeparatedByString:@"."] reverseObjectEnumerator].allObjects componentsJoinedByString:@"."];
  for (NSDictionary *type in NSBundle.mainBundle.infoDictionary[@"CFBundleURLTypes"]) {
    if ([type[@"CFBundleURLSchemes"] containsObject:scheme]) { return YES; }
  }
  return NO;
}

// Consistency check only. The API verifies Google's signature and atomically consumes the challenge nonce.
static BOOL NitomGoogleTokenMatches(NSString *token, NSString *nonce)
{
  NSArray<NSString *> *parts = [token componentsSeparatedByString:@"."];
  if (parts.count != 3) { return NO; }
  NSString *payload = [[parts[1] stringByReplacingOccurrencesOfString:@"-" withString:@"+"]
                        stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
  payload = [payload stringByPaddingToLength:((payload.length + 3) / 4) * 4 withString:@"=" startingAtIndex:0];
  NSData *data = [[NSData alloc] initWithBase64EncodedString:payload options:0];
  if (!data) { return NO; }
  id claims = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  return [claims isKindOfClass:NSDictionary.class] && [claims[@"nonce"] isEqual:nonce]
    && [claims[@"aud"] isEqual:NitomGoogleSetting(@"GIDServerClientID")];
}

@implementation NitomGoogleSignIn {
  NSUInteger _generation;
  BOOL _inFlight;
}
RCT_EXPORT_MODULE(NitomGoogleSignIn)
+ (BOOL)requiresMainQueueSetup { return NO; }
- (NSNumber *)isConfigured { return @(NitomGoogleConfigured()); }

- (void)signIn:(NSString *)nonce mode:(NSString *)mode resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  dispatch_async(dispatch_get_main_queue(), ^{
    if (!NitomGoogleConfigured()) {
      resolve(NitomGoogleResult(@"not_configured", nil, nil, nil, @"Google iOS/web client IDs or callback scheme are missing"));
      return;
    }
    if (nonce.length == 0 || (![mode isEqual:@"chooser"] && ![mode isEqual:@"silent"])) {
      resolve(NitomGoogleResult(@"unknown", nil, nil, nil, @"Invalid sign-in request"));
      return;
    }
    if (self->_inFlight) {
      resolve(NitomGoogleResult(@"interrupted", nil, nil, nil, @"A Google sign-in request is already active"));
      return;
    }
    if ([mode isEqual:@"silent"]) {
      // restorePreviousSignIn returns an earlier nonce. Never submit its cached token for a new challenge.
      resolve(NitomGoogleResult(@"no_credential", nil, nil, nil, @"A fresh nonce requires interactive Google sign-in on iOS"));
      return;
    }
    UIViewController *presenter = RCTPresentedViewController();
    if (!presenter || presenter.view.window == nil || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
      resolve(NitomGoogleResult(@"interrupted", nil, nil, nil, @"No active sign-in presenter"));
      return;
    }
    GIDSignIn *google = GIDSignIn.sharedInstance;
    google.configuration = [[GIDConfiguration alloc] initWithClientID:NitomGoogleSetting(@"GIDClientID")
                                                      serverClientID:NitomGoogleSetting(@"GIDServerClientID")];
    self->_inFlight = YES;
    NSUInteger generation = ++self->_generation;
    [google signInWithPresentingViewController:presenter hint:nil additionalScopes:nil nonce:nonce
                                   completion:^(GIDSignInResult *result, NSError *error) {
      self->_inFlight = NO;
      if (generation != self->_generation) {
        [google signOut];
        resolve(NitomGoogleResult(@"interrupted", nil, nil, nil, @"Sign-in was superseded by sign-out"));
        return;
      }
      if (error) {
        NSString *status = @"unknown";
        if ([error.domain isEqual:kGIDSignInErrorDomain] && error.code == kGIDSignInErrorCodeCanceled) { status = @"cancelled"; }
        else if ([error.domain isEqual:NSURLErrorDomain]) { status = @"network"; }
        // Descriptions can contain private provider details. Return only the domain and numeric code.
        resolve(NitomGoogleResult(status, nil, nil, nil, [NSString stringWithFormat:@"%@: %ld", error.domain, (long)error.code]));
        return;
      }
      NSString *token = result.user.idToken.tokenString;
      if (!token || !NitomGoogleTokenMatches(token, nonce)) {
        [google signOut];
        resolve(NitomGoogleResult(@"unknown", nil, nil, nil, @"Google token did not match this sign-in challenge/audience"));
        return;
      }
      resolve(NitomGoogleResult(@"ok", token, result.user.profile.email, result.user.profile.name, nil));
    }];
  });
}

- (void)clearCredentialState:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  dispatch_async(dispatch_get_main_queue(), ^{
    self->_generation++;
    [GIDSignIn.sharedInstance signOut];
    resolve(nil);
  });
}

- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:(const facebook::react::ObjCTurboModule::InitParams &)params
{
  return std::make_shared<facebook::react::NativeGoogleSignInSpecJSI>(params);
}
@end
