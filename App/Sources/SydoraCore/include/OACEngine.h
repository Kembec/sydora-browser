#import <AppKit/AppKit.h>

#include "SydoraCosmeticFilter.h"
#include "SydoraRequestFilter.h"

NS_ASSUME_NONNULL_BEGIN

/// Exported from Chrome's framework, which builds with hidden visibility
/// (engine/chromium).
#ifndef OAC_EXPORT
#define OAC_EXPORT __attribute__((visibility("default")))
#endif

/// The NSApplication subclass Chrome needs on macOS. Set it as
/// NSPrincipalClass and create it before anything else. In Chrome's
/// framework (engine/chromium) it is a BrowserCrApplication, which the
/// engine sets with OAC_APPLICATION_SUPERCLASS.
#ifndef OAC_APPLICATION_SUPERCLASS
#define OAC_APPLICATION_SUPERCLASS NSApplication
#endif
OAC_EXPORT
@interface OACApplication : OAC_APPLICATION_SUPERCLASS
@end

OAC_EXPORT
@interface OACEngineSettings : NSObject
/// Chromium's user data directory. Profiles live directly below it.
@property(copy) NSString* rootCachePath;
/// Unpacked extensions loaded into every profile (developer extensions).
@property(copy) NSArray<NSString*>* extensionPaths;
/// 0 disables remote debugging.
@property NSInteger remoteDebuggingPort;
/// Stores Chromium's encryption key in a fake keychain (a fixed password)
/// instead of the login keychain. For ad-hoc signed builds, which macOS would
/// otherwise ask about at every launch (see SafeStorage.swift).
@property BOOL useMockKeychain;
/// The login keychain item holding the encryption key ("Sydora Safe
/// Storage"), unless useMockKeychain is set.
@property(copy) NSString* keychainServiceName;
@property(copy) NSString* keychainAccountName;
/// Additional Chromium command-line switches ("name" or "name=value").
@property(copy) NSArray<NSString*>* extraSwitches;
@end

/// Process-wide Chromium lifecycle.
NS_SWIFT_UI_ACTOR
OAC_EXPORT
@interface OACEngine : NSObject

/// Loads the Chromium Embedded Framework. Call first, before NSApp exists.
+ (BOOL)loadFramework;
+ (BOOL)startWithSettings:(OACEngineSettings*)settings;
/// Runs |block| once Chromium is initialized and browsers can be created.
+ (void)whenReady:(dispatch_block_t)block;
+ (void)runMessageLoop;
/// Closes every browser, then ends the message loop.
+ (void)quit;
+ (void)shutdown;

@property(class, readonly) NSString* versionString;
/// The DevTools protocol port (0 when remote control is off).
@property(class, readonly) NSInteger remoteDebuggingPort;

/// Sydora was launched again while running (Chromium allows one process
/// per profile folder): the new launch's arguments arrive here and the new
/// process exits. Without a handler Chromium opens a plain Chrome window.
@property(class, nonatomic, copy, nullable) void (^relaunchHandler)(NSArray<NSString*>* arguments);

/// Asks |filter| about every request of every page, frame and worker, in
/// normal and private windows, before it reaches the network; NULL turns
/// filtering off (SydoraRequestFilter.h). Set it before runMessageLoop.
/// Engines built before this method existed don't respond to it: check
/// respondsToSelector: first.
+ (void)setRequestFilter:(nullable SydoraRequestFilter)filter;

/// Hides what blocked ads leave behind in every frame of Sydora's pages;
/// NULL turns it off for documents loaded from then on. |filter| must stay
/// valid (SydoraCosmeticFilter.h). As with setRequestFilter:, check
/// respondsToSelector: first.
+ (void)setCosmeticFilter:(nullable const SydoraCosmeticFilter*)filter;

@end

NS_ASSUME_NONNULL_END
