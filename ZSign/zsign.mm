#include "zsign.hpp"
#include "common/common.h"
#include "common/json.h"
#include "openssl.h"
#include "macho.h"
#include <libgen.h>
#include <dirent.h>
#include <getopt.h>
#include <stdlib.h>
#include <openssl/ocsp.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>
#include <openssl/pem.h>
#include <openssl/bio.h>
#include <openssl/ssl.h>
#include <openssl/err.h>
#include <openssl/asn1.h>
#include "timer.h"
#include "common/log.h"
#include "Utils.hpp"
#include "zsigner.h"

extern "C" {

int checkCert(NSData *key,
              NSString *pass,
              void(^completionHandler)(int status, NSDate* expirationDate, NSString* organizationalUnitName, NSString *error)) {
    const char* strPKeyFileData = (const char*)[key bytes];

    string strPassword = [pass cStringUsingEncoding:NSUTF8StringEncoding];
    
    ZLog::ClearLogs();

    __block ZSignAsset zSignAsset;
    
    if (!zSignAsset.InitSimple(strPKeyFileData, (int)[key length], nil, 0, strPassword)) {
        ZLog::ClearLogs();
        completionHandler(2, nil, nil, @"Unable to initialize certificate. Please check your password.");
        return -1;
    }
    
    X509* cert = (X509*)zSignAsset.m_x509Cert;
    BIO *brother1;
    unsigned long issuerHash = X509_issuer_name_hash((X509*)cert);
    if (0x817d2f7a == issuerHash) {
        brother1 = BIO_new_mem_buf(ZSignAsset::s_szAppleDevCACert, (int)strlen(ZSignAsset::s_szAppleDevCACert));
    } else if (0x9b16b75c == issuerHash) {
        brother1 = BIO_new_mem_buf(ZSignAsset::s_szAppleDevCACertG3, (int)strlen(ZSignAsset::s_szAppleDevCACertG3));
    } else {
        completionHandler(2, nil, nil, @"Unable to determine issuer of the certificate. Is it signed by Apple Developer?");
        return -2;
    }
    
    if (!brother1)
    {
        completionHandler(2, nil, nil, @"Unable to initialize issuer certificate.");
        return -3;
    }
    
    X509 *issuer = PEM_read_bio_X509(brother1, NULL, 0, NULL);
    
    if (!cert || !issuer) {
        completionHandler(2, nil, nil, @"Error loading cert or issuer");
        return -4;
    }

    
    // Extract OCSP URL from cert
    STACK_OF(ACCESS_DESCRIPTION)* aia = (STACK_OF(ACCESS_DESCRIPTION)*)X509_get_ext_d2i((X509*)cert, NID_info_access, 0, 0);
    if (!aia) {
        completionHandler(2, nil, nil, @"No AIA (OCSP) extension found in certificate");
        return -5;
    }
    
    ASN1_IA5STRING* uri = nullptr;
    for (int i = 0; i < sk_ACCESS_DESCRIPTION_num(aia); i++) {
        ACCESS_DESCRIPTION* ad = sk_ACCESS_DESCRIPTION_value(aia, i);
        if (OBJ_obj2nid(ad->method) == NID_ad_OCSP &&
            ad->location->type == GEN_URI) {
            uri = ad->location->d.uniformResourceIdentifier;
            
            break;
        }
    }

    
    if (!uri) {
        completionHandler(2, nil, nil, @"No OCSP URI found in certificate.");
        return -6;
    }

    OCSP_REQUEST* req = OCSP_REQUEST_new();
    OCSP_CERTID* cert_id = OCSP_cert_to_id(nullptr, (X509*)cert, issuer);
    OCSP_request_add0_id(req, cert_id);  // Ownership transferred to request
    cert_id = OCSP_cert_to_id(nullptr, (X509*)cert, issuer);
    unsigned char* der = 0;
    int len = i2d_OCSP_REQUEST(req, &der);

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithUTF8String:(const char *)uri->data]]];
    [request setHTTPMethod:@"POST"];
    [request setHTTPBody:[NSData dataWithBytes:der length:len]];
    [request setValue:@"application/ocsp-request" forHTTPHeaderField:@"Content-Type"];
    [request setValue:@"application/ocsp-response" forHTTPHeaderField:@"Accept"];
    
    OPENSSL_free(der);
    if (aia) {
        sk_ACCESS_DESCRIPTION_pop_free(aia, ACCESS_DESCRIPTION_free);
    }
    OCSP_REQUEST_free(req);
    X509_free(issuer);
    BIO_free(brother1);

    NSURLSession *session = [NSURLSession sharedSession];
    NSURLSessionDataTask *task = [session dataTaskWithRequest:request
                                            completionHandler:^(NSData * _Nullable data,
                                                                NSURLResponse * _Nullable response,
                                                                NSError * _Nullable error) {
        if (error) {
            completionHandler(2, nil, nil, error.localizedDescription);
            return;
        }

        NSHTTPURLResponse *httpResponse = (NSHTTPURLResponse *)response;
        if (httpResponse.statusCode == 200 && data) {
            // You can save `data` or parse the response
            const void *respBytes = [data bytes];
            OCSP_RESPONSE *resp = 0;
            d2i_OCSP_RESPONSE(&resp, (const unsigned char**)&respBytes, data.length);
            if(!resp) {
                completionHandler(2, nil, nil, @"Failed to decode OCSP response.");
                return;
            }
            OCSP_BASICRESP *basic = OCSP_response_get1_basic(resp);
            ASN1_TIME *expirationDateAsn1 = X509_get_notAfter(cert);
            NSString* organizationalUnitName = nil;
            X509_NAME* subject_name = X509_get_subject_name(cert);
            int ouIndex = X509_NAME_get_index_by_NID(subject_name, NID_organizationalUnitName, -1);
            if(ouIndex >= 0) {
                X509_NAME_ENTRY* ext = X509_NAME_get_entry(subject_name, ouIndex);
                ASN1_STRING* ouAsn1Str = X509_NAME_ENTRY_get_data(ext);
                organizationalUnitName = @((const char*)ASN1_STRING_get0_data(ouAsn1Str));
            }
            NSLog(@"organizationalUnitName = %@", organizationalUnitName);
            // notAfter is a time in UTC. OpenSSL reads it field by field, so
            // the calendar and region set on the device can't change the date.
            NSDate *expirationDate = nil;
            struct tm expirationTime = {};
            if (ASN1_TIME_to_tm(expirationDateAsn1, &expirationTime) == 1) {
                expirationDate = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)timegm(&expirationTime)];
            }

            int status, reason;
            if (OCSP_resp_find_status(basic, cert_id, &status, &reason, NULL, NULL, NULL)) {
                completionHandler(status, expirationDate, organizationalUnitName, nil);
            } else {
                completionHandler(2, expirationDate, organizationalUnitName, nil);
            }
            
            OCSP_CERTID_free(cert_id);
            OCSP_BASICRESP_free(basic);
            OCSP_RESPONSE_free(resp);
            
            
        } else {
            completionHandler(2, nil, nil, @"Invalid response or no data");
            return;
        }
    }];

    [task resume];
    return 1;
}

// The process-wide signing slots (2.0.0.46): every signing
// entry point shares the same two, so concurrent sign calls
// cannot multiply the mmap footprint past what one call
// allows.
static dispatch_semaphore_t zcSignSlots(void) {
    static dispatch_semaphore_t slots;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        slots = dispatch_semaphore_create(2);
    });
    return slots;
}

// Removes the side files a signing run can leave next to a temp
// copy: the per-arch realloc outputs and the rebuilt fat file.
static void removeSignSideFiles(NSString* tempPath) {
    NSFileManager* fm = NSFileManager.defaultManager;
    [fm removeItemAtPath:[tempPath stringByAppendingString:@".fato"] error:nil];
    NSString* dir = tempPath.stringByDeletingLastPathComponent;
    NSString* prefix = [tempPath.lastPathComponent stringByAppendingString:@".archo."];
    for (NSString* name in [fm contentsOfDirectoryAtPath:dir error:nil] ?: @[]) {
        if ([name hasPrefix:prefix]) {
            [fm removeItemAtPath:[dir stringByAppendingPathComponent:name] error:nil];
        }
    }
}

// Signs one Mach-O through a temp copy beside it and renames the
// signed copy over the original, so a process death mid-sign
// leaves the original file untouched instead of half-written.
// The rename also gives the file a fresh inode, which refreshes
// the kernel signature cache the way refreshFile did.
static NSString* signOneMachO(ZSignAsset* pSignAsset, NSString* machoPath, const string& strBundleId, NSUInteger index) {
    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* tempPath = [machoPath stringByAppendingFormat:@".zc-signing-%d-%lu", (int)getpid(), (unsigned long)index];
    [fm removeItemAtPath:tempPath error:nil];
    NSError* error = nil;
    if (![fm copyItemAtPath:machoPath toPath:tempPath error:&error]) {
        return [NSString stringWithFormat:@"Failed to copy %@ for signing: %@", machoPath, error.localizedDescription];
    }

    NSString* errorMsg = nil;
    ZMachO* macho = new ZMachO();
    if (!macho->Init(tempPath.UTF8String)) {
        ZLog::ErrorV(">>> Invalid mach-o file! %s\n", machoPath.UTF8String);
        errorMsg = [NSString stringWithFormat:@"Invalid mach-o file! %@", machoPath];
    } else if (!macho->Sign(pSignAsset, true, strBundleId, "", "", "")) {
        errorMsg = [NSString stringWithFormat:@"Failed to Sign %@", machoPath];
    }
    delete macho;
    removeSignSideFiles(tempPath);

    if (errorMsg) {
        [fm removeItemAtPath:tempPath error:nil];
        return errorMsg;
    }
    if (rename(tempPath.UTF8String, machoPath.UTF8String) != 0) {
        [fm removeItemAtPath:tempPath error:nil];
        return [NSString stringWithFormat:@"Failed to replace %@ after signing: %s", machoPath, strerror(errno)];
    }
    return nil;
}

@implementation ZSigner
+ (NSProgress*)signMachOPathArr:(NSArray<NSString*>*)machoPathArr bundleId:(NSString *)bundleId cert:(NSData *)key
                            pass:(NSString *)pass completionHandler:(void(^)(BOOL success, NSError *error))completionHandler {
    NSProgress* progress = [NSProgress progressWithTotalUnitCount:(int64_t)machoPathArr.count];
    ZLog::ClearLogs();
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        ZSignAsset* pSignAsset = new ZSignAsset();
        const char* strPKeyFileData = (const char*)[key bytes];
        const char* strPassword = [pass cStringUsingEncoding:NSUTF8StringEncoding];
        string strBundleId(bundleId.UTF8String);

        bool ret = pSignAsset->InitSimple(strPKeyFileData, (int)[key length], nil, 0, strPassword);
        if (!ret) {
            delete pSignAsset;
            NSError* initError = [NSError errorWithDomain:@"Failed to Sign" code:-1 userInfo:@{
                NSLocalizedDescriptionKey: @"Failed to initialize zSignAsset. Maybe wrong password?"
            }];
            dispatch_async(dispatch_get_main_queue(), ^{
                completionHandler(NO, initError);
            });
            return;
        }

        NSMutableArray<NSString *>* errorList = [NSMutableArray new];
        // Signing mmaps each file read-write and faults every page
        // in to hash it, so signing a large bundle's files all at
        // once spikes the footprint until iOS kills the host
        // (2.0.0.42: a large app's install died mid-sign and left
        // a half-signed bundle). At most two files sign at once,
        // and a file over 96 MB takes both slots, so it signs
        // alone. Each file's pages go back when its ZMachO dies
        // at the end of its turn. The slots are process-wide
        // (2.0.0.46): they used to be created per call, so an
        // install and a force-resign running together each took
        // two slots and the footprint spiked exactly as before.
        dispatch_semaphore_t slots = zcSignSlots();
        dispatch_queue_t serialQueue = dispatch_queue_create("com.zsign.signqueue", DISPATCH_QUEUE_SERIAL);
        dispatch_group_t group = dispatch_group_create();
        dispatch_queue_t concurrentQueue = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
        NSFileManager* fm = NSFileManager.defaultManager;

        NSUInteger index = 0;
        for (NSString* machoPath in machoPathArr) {
            NSUInteger fileIndex = index++;
            dispatch_group_async(group, concurrentQueue, ^{
                @autoreleasepool {
                    uint64_t fileSize = [[fm attributesOfItemAtPath:machoPath error:nil][NSFileSize] unsignedLongLongValue];
                    bool takesBothSlots = fileSize > 96ull * 1024 * 1024;
                    dispatch_semaphore_wait(slots, DISPATCH_TIME_FOREVER);
                    if (takesBothSlots) {
                        dispatch_semaphore_wait(slots, DISPATCH_TIME_FOREVER);
                    }
                    NSString* errorMsg = signOneMachO(pSignAsset, machoPath, strBundleId, fileIndex);
                    if (takesBothSlots) {
                        dispatch_semaphore_signal(slots);
                    }
                    dispatch_semaphore_signal(slots);

                    dispatch_sync(serialQueue, ^{
                        if (errorMsg) {
                            [errorList addObject:errorMsg];
                        }
                        progress.completedUnitCount++;
                    });
                }
            });
        }

        dispatch_group_wait(group, DISPATCH_TIME_FOREVER);

        delete pSignAsset;
        if (errorList.count > 0) {
            NSError* signingError = [NSError errorWithDomain:@"Failed to Sign" code:-1 userInfo:@{
                NSLocalizedDescriptionKey: [errorList componentsJoinedByString:@"\n"]
            }];
            completionHandler(NO, signingError);
        } else {
            completionHandler(YES, nil);
        }

    });

    return progress;
}

+ (NSProgress*)signWithAppPath:(NSString *)appPath bundleId:(NSString *)bundleId cert:(NSData *)key pass:(NSString *)pass
             completionHandler:(void (^)(BOOL success, NSError *error))completionHandler {

    NSURL* bundleURL = [NSURL fileURLWithPath:appPath];
        
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDirectoryEnumerator *enumerator = [fm enumeratorAtURL:bundleURL includingPropertiesForKeys:@[NSURLIsRegularFileKey] options:NSDirectoryEnumerationSkipsHiddenFiles errorHandler:nil];
    NSMutableArray* filesToSign = [NSMutableArray new];
    
    NSError* error;
    
    for (NSURL *fileURL in enumerator) {
        NSNumber *isRegularFile = nil;
        if (![fileURL getResourceValue:&isRegularFile forKey:NSURLIsRegularFileKey error:&error] || ![isRegularFile boolValue]) {
            continue;
        }
        if(!is_64bit_macho(fileURL.path.UTF8String)) {
            continue;
        }
        [filesToSign addObject:fileURL.path];
    }
    
    return [ZSigner signMachOPathArr:filesToSign bundleId:bundleId cert:key pass:pass completionHandler:completionHandler];
}

+ (BOOL)adhocSignMachOAtPath:(NSString *)path bundleId:(NSString*)bundleId entitlementData:(NSData *)entitlementData {
    ZLog::ClearLogs();

    // Adhoc signing takes a shared slot too
    // (2.0.0.46), so it cannot stack its mmap on
    // top of a bundle sign already holding both.
    dispatch_semaphore_t slots = zcSignSlots();
    dispatch_semaphore_wait(slots, DISPATCH_TIME_FOREVER);

    ZSignAsset zSignAsset;
    zSignAsset.InitAdhoc([entitlementData bytes], (int)[entitlementData length]);

    ZMachO* macho = new ZMachO();
    if (!macho->Init(path.UTF8String)) {
        ZLog::ErrorV(">>> Invalid mach-o file! %s\n", path.UTF8String);
        delete macho;
        dispatch_semaphore_signal(slots);
        return false;
    }

    string strInfoSHA1;
    string strInfoSHA256;
    string strCodeResourcesData;
    string strBundleId(bundleId.UTF8String);
    bool bRet = macho->Sign(&zSignAsset, true, strBundleId, strInfoSHA1, strInfoSHA256, strCodeResourcesData);
    delete macho;
    dispatch_semaphore_signal(slots);
    return bRet;
}

// this method is used to get teamId for ADP/Enterprise certs ,don't use it in normal jitless
+ (NSString*)getTeamIdWithCert:(NSData *)cert pass:(NSString *)pass {
    string strPassword;

    const char* strPKeyFileData = (const char*)[cert bytes];

    strPassword = [pass cStringUsingEncoding:NSUTF8StringEncoding];
    
    ZLog::ClearLogs();

    __block ZSignAsset zSignAsset;
    
    if (!zSignAsset.InitSimple(strPKeyFileData, (int)[cert length], nil, 0, strPassword)) {
        ZLog::ClearLogs();
        return nil;
    }
    NSString* teamId = [NSString stringWithUTF8String:zSignAsset.m_strTeamId.c_str()];
    return teamId;
}

+ (int)checkCert:(NSData *)cert pass:(NSString *)pass completionHandler:(void(^)(int status, NSDate* expirationDate, NSString* organizationalUnitName, NSString *error))completionHandler {
    return checkCert(cert, pass, completionHandler);
}
@end

}
