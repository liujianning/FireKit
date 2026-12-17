//
//  LinkManager.h
//
//  Discovers a screen, confirms the companion app with GET, then POSTs a deep link.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, LinkResult) {
    LinkResultSuccess = 0,
    /// Companion app is not installed, and the TV store did not open
    LinkResultNotInstalled,
    LinkResultFailed,
    /// installByASIN opened the store on the TV
    LinkResultStoreOpened,
};

@class LinkDevice;
@class LinkManager;

@protocol LinkManagerDelegate <NSObject>
@optional
- (void)linkManagerDidUpdateDevices:(LinkManager *)manager;
@end

@interface LinkDevice : NSObject

@property (nonatomic, copy) NSString *deviceId;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *ipAddress;

@end

@interface LinkManager : NSObject

+ (instancetype)sharedManager;

@property (nonatomic, weak, nullable) id<LinkManagerDelegate> delegate;
@property (nonatomic, copy, readonly) NSArray<LinkDevice *> *discoveredDevices;

- (void)beginSweep;
/// Stops Fling and SSDP. Keeps found devices and install services so a later open can still check the companion app.
- (void)endSweep;
/// Call when leaving the page. Stops the sweep and closes install services.
- (void)leaveSweep;
/// Whether a sweep is still running.
@property (nonatomic, assign, readonly) BOOL sweeping;

/// Asks whether the package is installed on this host. installed is YES when it is. known is NO when this check could not tell.
- (void)readPackage:(NSString *)appId
               host:(LinkDevice *)device
               done:(void (^)(BOOL installed, BOOL known))done;
/// Whether this host's install service is already available.
- (BOOL)hostReady:(LinkDevice *)device;
/// package is the TV package name. store is the store product id. Asks the install service first, calls installByASIN when missing, then POSTs the link when installed.
- (void)sendToHost:(LinkDevice *)device
           package:(NSString *)appId
             store:(NSString *)storeId
              link:(NSString *)deepLink
              done:(void (^)(LinkResult result, NSString * _Nullable message))done;

@end

NS_ASSUME_NONNULL_END
