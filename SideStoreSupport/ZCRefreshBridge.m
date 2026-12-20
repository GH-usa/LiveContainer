//
//  ZCRefreshBridge.m
//  SideStoreSupport
//
//  Registers the signing widget's refresh ask at load
//  (2.0.0.51): the widget posts ZCRefreshAllRequested,
//  and ZCRefreshBridge runs the background refresh.
//  Looked up by name so this file needs no generated
//  Swift header.
//

#import <Foundation/Foundation.h>

@interface ZCRefreshBridgeObserver : NSObject
@end

@implementation ZCRefreshBridgeObserver

+ (void)load {
    [[NSNotificationCenter defaultCenter] addObserverForName:@"ZCRefreshAllRequested"
                                                      object:nil
                                                       queue:NSOperationQueue.mainQueue
                                                  usingBlock:^(NSNotification *note) {
        Class bridge = NSClassFromString(@"ZCRefreshBridge");
        id shared = [bridge performSelector:@selector(shared)];
        [shared performSelector:@selector(refreshAll)];
    }];
}

@end
