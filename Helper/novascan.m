// novascan — moteur de scan natif pour le Brother DS-720D, sans pilote ni
// extension noyau Brother, et sans Rosetta.
//
// EXPÉRIMENTAL. Le moteur par défaut de l'app reste Helper/twainscan.m.
//
// Comment ça marche
// -----------------
// Le DS-720D se présente à macOS comme une clé USB (interface « mass storage »,
// classe 08/06/50). macOS y attache donc son pilote de stockage et personne
// d'autre ne peut parler au scanner. Deux étapes :
//
//   1. `novascan prepare` (administrateur) : demande à macOS de reconfigurer le
//      scanner SANS lui rattacher de pilote, puis rend la main. Cette commande
//      ne prend aucun paramètre, n'ouvre pas l'interface, n'envoie aucune
//      commande au scanner et ne lit ni n'écrit aucun fichier. L'effet dure
//      jusqu'au débranchement du scanner.
//   2. `novascan status` / `novascan scan` (utilisateur normal) : ouvre les deux
//      canaux USB et pilote le scanner.
//
// Protocole
// ---------
// Transport USB « Bulk-Only » (CBW de 31 octets, CSW de 13 octets) portant une
// commande constructeur de 16 octets `c5 07 …` (pont Novatek, signature « NOVA »)
// qui transporte elle-même des commandes scanner de 10 octets de type Avision :
// 12 = identité, 24 = fenêtre de scan, 16 = réserver, 1b = démarrer/arrêter,
// 28 = lire, 17 = libérer. L'image est lue dans la mémoire du scanner (`c3 07`).
//
// Les faits de protocole viennent des notes d'interopérabilité du projet
// indépendant Korben00/ds720d-macos (licence MIT, © 2026 Korben), fichier
// docs/protocol.md. Voir THIRD-PARTY.md. Aucun code Brother n'est utilisé.
//
// Sortie : une ligne `@@SCAN {json}` par événement, comme twainscan.
//
// Usage :
//   novascan prepare                       (root)
//   novascan prepare --any                 (root) pour le diagnostic d'un autre modèle DSmobile
//   novascan probe                         diagnostic en lecture seule, tout modèle DSmobile
//   novascan install-service               (root) installe le service d'autorisation
//   novascan uninstall-service             (root) le retire
//   novascan status [--media] [--verbose]
//   novascan scan --mode color|gray|bw --dpi 150|200|300 [--duplex]
//                 [--sheets N] [--wait S] [--raw] [--verbose] --out DOSSIER
//   novascan decode FICHIER.raw --mode … --dpi … [--duplex] --out DOSSIER
//       (retraite une capture brute gardée avec --raw, sans le scanner)

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/usb/USB.h>
#import <IOUSBHost/IOUSBHost.h>
#import <xpc/xpc.h>
#include <mach-o/dyld.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>

// Service d'autorisation facultatif (voir Helper/novaprepared.m).
#define SERVICE_NAME "io.github.10yar.BrotherPortableScanner.usbprepare"
static NSString *const kServiceBinaryPath = @"/Library/PrivilegedHelperTools/" SERVICE_NAME;
static NSString *const kServicePlistPath = @"/Library/LaunchDaemons/" SERVICE_NAME ".plist";

enum {
    kVendorID = 0x04f9,
    kProductID = 0x60e2,                    // Brother DS-720D, seul modèle pris en charge
    kNativeDPI = 300,
    kNativeWidth = 2592,                    // pixels par ligne (8,64 pouces)
    kBytesPerLine = kNativeWidth * 3,       // trois plans R, V, B à la suite
    kStripeRows = 80,                       // recto et verso alternent par bandes de 80 lignes
    kMaxRowsPerFace = 4335,                 // 14 pouces + décalage du capteur verso
    kBlockBytes = kBytesPerLine * kStripeRows,
    kMaxCaptureBytes = 80000000,
    kMaxBlocks = 256,
};

// Niveaux visés par l'étalonnage interne du scanner (réponse à la commande
// « format d'étalonnage ») : noir = 10, blanc de référence = 190 sur 255.
static int gDarkTarget = 10, gWhiteTarget = 190;

static BOOL gVerbose = NO;
// Modèle visé. Toujours le DS-720D, sauf pour le diagnostic (`probe`, `prepare --any`)
// qui accepte tout scanner Brother DSmobile pour en relever les caractéristiques.
static int gProductID = kProductID;
static volatile sig_atomic_t gCancel = 0;
static int gPagesDone = 0;
static int gSheetsDone = 0;

// MARK: - Sortie

static void emit(NSDictionary *event) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:event options:0 error:NULL];
    if (!json) return;
    fprintf(stdout, "@@SCAN %.*s\n", (int)json.length, (const char *)json.bytes);
    fflush(stdout);
}

static void emitError(NSString *code, NSString *message) {
    emit(@{ @"event": @"error", @"code": code, @"message": message, @"rc": @0, @"cc": @0 });
}

static NSString *hex(const uint8_t *bytes, size_t length) {
    NSMutableString *s = [NSMutableString stringWithCapacity:length * 3];
    for (size_t i = 0; i < length; i++) [s appendFormat:@"%02x%s", bytes[i], i + 1 < length ? " " : ""];
    return s;
}

static void debug(NSString *what, NSString *detail) {
    if (gVerbose) emit(@{ @"event": @"debug", @"what": what, @"detail": detail ?: @"" });
}

// Dernière erreur technique, en clair (pour le champ « message »).
static NSString *gFailure = nil;
static NSString *gFailureCode = nil;

static BOOL fail(NSString *code, NSString *message) {
    if (!gFailure) { gFailure = message; gFailureCode = code; }
    return NO;
}

static void clearFailure(void) { gFailure = nil; gFailureCode = nil; }

// MARK: - Octets

static uint32_t readLE32(const uint8_t *b) {
    return (uint32_t)b[0] | ((uint32_t)b[1] << 8) | ((uint32_t)b[2] << 16) | ((uint32_t)b[3] << 24);
}
static void writeLE32(uint8_t *b, uint32_t n) { for (int i = 0; i < 4; i++) b[i] = (uint8_t)(n >> (8 * i)); }
static void writeBE16(uint8_t *b, uint16_t n) { b[0] = (uint8_t)(n >> 8); b[1] = (uint8_t)n; }
static void writeBE32(uint8_t *b, uint32_t n) { for (int i = 0; i < 4; i++) b[i] = (uint8_t)(n >> (24 - 8 * i)); }

// MARK: - Recherche du scanner dans le registre macOS

// Renvoie le service unique correspondant, ou 0. *count reçoit le nombre trouvé.
static io_service_t copyService(const char *className, NSDictionary *properties, int *count) {
    CFMutableDictionaryRef match = IOServiceMatching(className);
    CFDictionarySetValue(match, CFSTR("IOPropertyMatch"), (__bridge CFDictionaryRef)properties);
    io_iterator_t iterator = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(MACH_PORT_NULL, match, &iterator) != KERN_SUCCESS) {
        if (count) *count = 0;
        return IO_OBJECT_NULL;
    }
    io_service_t first = IO_OBJECT_NULL, next;
    int found = 0;
    while ((next = IOIteratorNext(iterator))) {
        if (found++ == 0) first = next; else IOObjectRelease(next);
    }
    IOObjectRelease(iterator);
    if (count) *count = found;
    if (found != 1 && first) { IOObjectRelease(first); first = IO_OBJECT_NULL; }
    return first;
}

static io_service_t copyDeviceService(int *count) {
    return copyService("IOUSBHostDevice", @{ @"idVendor": @(kVendorID), @"idProduct": @(gProductID) }, count);
}

static io_service_t copyInterfaceService(int *count) {
    return copyService("IOUSBHostInterface",
                       @{ @"idVendor": @(kVendorID), @"idProduct": @(gProductID),
                          @"bInterfaceNumber": @0, @"bInterfaceClass": @8,
                          @"bInterfaceSubClass": @6, @"bInterfaceProtocol": @0x50 }, count);
}

// Nom de la classe du premier pilote ou client rattaché à l'interface, ou nil.
static NSString *attachedClientClass(io_service_t interface) {
    io_iterator_t children = IO_OBJECT_NULL;
    if (IORegistryEntryGetChildIterator(interface, kIOServicePlane, &children) != KERN_SUCCESS) return nil;
    NSString *name = nil;
    io_object_t child;
    while ((child = IOIteratorNext(children))) {
        if (!name) {
            io_name_t className = {0};
            if (IOObjectGetClass(child, className) == KERN_SUCCESS) name = @(className);
        }
        IOObjectRelease(child);
    }
    IOObjectRelease(children);
    return name;
}

// MARK: - Diagnostic : recherche d'un scanner Brother DSmobile quelconque

static NSString *gProbeName = nil;
static int gProbeRelease = 0;

// Cherche un scanner portable Brother (nom USB « DS-… » ou « MDS-… ») et en fait
// le modèle visé. Le filtre sur le nom évite de toucher une imprimante Brother
// dont le lecteur de cartes se présente aussi comme un périphérique de stockage.
// Renvoie le nombre de scanners trouvés ; le modèle n'est retenu que s'il y en a un seul.
static int selectAnyDSMobile(void) {
    CFMutableDictionaryRef match = IOServiceMatching("IOUSBHostDevice");
    CFDictionarySetValue(match, CFSTR("IOPropertyMatch"), (__bridge CFDictionaryRef)@{ @"idVendor": @(kVendorID) });
    io_iterator_t iterator = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(MACH_PORT_NULL, match, &iterator) != KERN_SUCCESS) return 0;
    int found = 0;
    io_service_t device;
    while ((device = IOIteratorNext(iterator))) {
        NSString *name = CFBridgingRelease(IORegistryEntryCreateCFProperty(device, CFSTR("USB Product Name"), NULL, 0));
        NSNumber *product = CFBridgingRelease(IORegistryEntryCreateCFProperty(device, CFSTR("idProduct"), NULL, 0));
        NSNumber *release = CFBridgingRelease(IORegistryEntryCreateCFProperty(device, CFSTR("bcdDevice"), NULL, 0));
        IOObjectRelease(device);
        NSString *upper = [[name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] uppercaseString];
        if (!product || !([upper hasPrefix:@"DS-"] || [upper hasPrefix:@"MDS-"])) continue;
        if (found++ == 0) {
            gProductID = product.intValue;
            gProbeName = upper;
            gProbeRelease = release.intValue;
        }
    }
    IOObjectRelease(iterator);
    if (found != 1) gProductID = kProductID;
    return found;
}

// MARK: - Étape administrateur : détacher le pilote de stockage

// Capture le scanner, le reconfigure sans rattacher de pilote aux interfaces,
// puis rend la main sans réinitialiser l'USB. Rien d'autre.
static int runPrepare(void) {
    if (geteuid() != 0) {
        emitError(@"not_root", @"Cette étape demande les droits administrateur (sudo).");
        return 1;
    }
    int count = 0;
    io_service_t service = copyDeviceService(&count);
    if (!service) {
        emitError(count ? @"several" : @"offline",
                  count ? @"Plusieurs scanners identiques sont branchés ; n'en laisser qu'un."
                        : @"Scanner introuvable.");
        return 1;
    }
    NSError *error = nil;
    IOUSBHostDevice *device = [[IOUSBHostDevice alloc] initWithIOService:service
                                                                 options:IOUSBHostObjectInitOptionsDeviceCapture
                                                                   queue:nil
                                                                   error:&error
                                                         interestHandler:nil];
    IOObjectRelease(service);
    if (!device) {
        emitError(@"capture", [NSString stringWithFormat:@"macOS a refusé la capture USB : %@", error.localizedDescription]);
        return 1;
    }
    BOOL ok = NO;
    const IOUSBConfigurationDescriptor *config = [device configurationDescriptorWithIndex:0 error:&error];
    if (config) ok = [device configureWithValue:config->bConfigurationValue matchInterfaces:NO error:&error];
    [device destroyWithOptions:IOUSBHostObjectDestroyOptionsDeviceSurrender];
    if (!ok) {
        emitError(@"capture", [NSString stringWithFormat:@"Reconfiguration USB impossible : %@", error.localizedDescription]);
        return 1;
    }
    emit(@{ @"event": @"prepared" });
    return 0;
}

// MARK: - Service d'autorisation (facultatif)

// Demande au service installé de libérer le scanner. Renvoie NO si le service
// n'est pas installé, ne répond pas, ou a échoué : on retombe alors sur la
// demande de mot de passe. Aucune donnée utile n'est envoyée au service.
static BOOL requestServicePrepare(void) {
    if (![NSFileManager.defaultManager fileExistsAtPath:kServicePlistPath]) return NO;
    BOOL ok = NO;
    for (int attempt = 0; attempt < 2 && !ok; attempt++) {
        // « PRIVILEGED » : n'accepter que le service du domaine système (root),
        // pas un imposteur enregistré dans la session de l'utilisateur.
        xpc_connection_t connection = xpc_connection_create_mach_service(SERVICE_NAME, NULL,
                                                                         XPC_CONNECTION_MACH_SERVICE_PRIVILEGED);
        if (!connection) return NO;
        xpc_connection_set_event_handler(connection, ^(xpc_object_t event) { (void)event; });
        xpc_connection_resume(connection);
        xpc_object_t message = xpc_dictionary_create(NULL, NULL, 0);
        xpc_dictionary_set_string(message, "operation", "prepare");
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        __block BOOL replied = NO, success = NO;
        __block NSString *problem = nil;
        xpc_connection_send_message_with_reply(connection, message, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0),
                                               ^(xpc_object_t reply) {
            if (xpc_get_type(reply) == XPC_TYPE_DICTIONARY) {
                replied = YES;
                success = xpc_dictionary_get_bool(reply, "ok");
                const char *text = xpc_dictionary_get_string(reply, "error");
                if (text) problem = @(text);
            }
            dispatch_semaphore_signal(done);
        });
        long timedOut = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
        xpc_connection_cancel(connection);
        debug(@"service", [NSString stringWithFormat:@"essai %d : replied=%d ok=%d %@%s", attempt + 1, replied, success,
                           problem ?: @"", timedOut ? " (délai dépassé)" : ""]);
        ok = replied && success;
        if (replied || timedOut) break;      // sinon : service en train de s'arrêter, un second essai le relance
    }
    return ok;
}

static int runCommand(const char *path, char *const arguments[]) {
    pid_t pid = 0;
    extern char **environ;
    if (posix_spawn(&pid, path, NULL, NULL, arguments, environ) != 0) return -1;
    int status = 0;
    if (waitpid(pid, &status, 0) < 0) return -1;
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

// Installe le service (root). Le binaire est recopié octet par octet dans un
// fichier neuf appartenant à root : après l'installation, plus rien de ce qui
// tourne en administrateur ne se trouve dans un dossier modifiable par l'utilisateur.
static int runInstallService(void) {
    if (geteuid() != 0) {
        emitError(@"not_root", @"Cette étape demande les droits administrateur (sudo).");
        return 1;
    }
    char executable[4096];
    uint32_t size = sizeof executable;
    if (_NSGetExecutablePath(executable, &size) != 0) { emitError(@"install", @"Chemin de l'outil introuvable."); return 1; }
    NSString *source = [[[@(executable) stringByResolvingSymlinksInPath] stringByDeletingLastPathComponent]
                        stringByAppendingPathComponent:@"novaprepared"];
    NSData *binary = [NSData dataWithContentsOfFile:source];
    if (binary.length < 1000) { emitError(@"install", @"Le service est absent de l'application."); return 1; }

    NSFileManager *files = NSFileManager.defaultManager;
    NSDictionary *rootOwned = @{ NSFileOwnerAccountID: @0, NSFileGroupOwnerAccountID: @0 };
    NSMutableDictionary *toolAttributes = [rootOwned mutableCopy];
    toolAttributes[NSFilePosixPermissions] = @0755;
    NSMutableDictionary *plistAttributes = [rootOwned mutableCopy];
    plistAttributes[NSFilePosixPermissions] = @0644;

    NSString *folder = [kServiceBinaryPath stringByDeletingLastPathComponent];
    NSError *error = nil;
    if (![files fileExistsAtPath:folder] &&
        ![files createDirectoryAtPath:folder withIntermediateDirectories:NO attributes:toolAttributes error:&error]) {
        emitError(@"install", [NSString stringWithFormat:@"Dossier système inaccessible : %@", error.localizedDescription]);
        return 1;
    }
    // Arrêter une version précédente avant de la remplacer.
    char *bootout[] = { "launchctl", "bootout", "system/" SERVICE_NAME, NULL };
    runCommand("/bin/launchctl", bootout);

    NSDictionary *plist = @{ @"Label": @SERVICE_NAME,
                             @"ProgramArguments": @[ kServiceBinaryPath ],
                             @"MachServices": @{ @SERVICE_NAME: @YES },
                             @"ProcessType": @"Interactive" };
    NSData *plistData = [NSPropertyListSerialization dataWithPropertyList:plist format:NSPropertyListXMLFormat_v1_0
                                                                  options:0 error:&error];
    [files removeItemAtPath:kServiceBinaryPath error:NULL];
    [files removeItemAtPath:kServicePlistPath error:NULL];
    if (![files createFileAtPath:kServiceBinaryPath contents:binary attributes:toolAttributes] ||
        !plistData || ![files createFileAtPath:kServicePlistPath contents:plistData attributes:plistAttributes]) {
        [files removeItemAtPath:kServiceBinaryPath error:NULL];
        [files removeItemAtPath:kServicePlistPath error:NULL];
        emitError(@"install", @"Écriture des fichiers du service impossible.");
        return 1;
    }
    char *bootstrap[] = { "launchctl", "bootstrap", "system", (char *)kServicePlistPath.fileSystemRepresentation, NULL };
    int status = runCommand("/bin/launchctl", bootstrap);
    if (status != 0) {
        [files removeItemAtPath:kServiceBinaryPath error:NULL];
        [files removeItemAtPath:kServicePlistPath error:NULL];
        emitError(@"install", [NSString stringWithFormat:@"macOS a refusé d'enregistrer le service (code %d). Rien n'a été installé.", status]);
        return 1;
    }
    emit(@{ @"event": @"service_installed" });
    return 0;
}

// Désinstalle le service (root) : arrêt, puis suppression de ses deux fichiers.
static int runUninstallService(void) {
    if (geteuid() != 0) {
        emitError(@"not_root", @"Cette étape demande les droits administrateur (sudo).");
        return 1;
    }
    char *bootout[] = { "launchctl", "bootout", "system/" SERVICE_NAME, NULL };
    runCommand("/bin/launchctl", bootout);
    NSFileManager *files = NSFileManager.defaultManager;
    [files removeItemAtPath:kServiceBinaryPath error:NULL];
    [files removeItemAtPath:kServicePlistPath error:NULL];
    if ([files fileExistsAtPath:kServiceBinaryPath] || [files fileExistsAtPath:kServicePlistPath]) {
        emitError(@"install", @"Suppression des fichiers du service impossible.");
        return 1;
    }
    emit(@{ @"event": @"service_removed" });
    return 0;
}

// MARK: - Transport USB (Bulk-Only Transport)

static IOUSBHostInterface *gInterface = nil;
static IOUSBHostPipe *gPipeIn = nil, *gPipeOut = nil;
static uint32_t gTag = 0;
static BOOL gPoisoned = NO;      // trame inattendue : on n'envoie plus rien

static void closeUSB(void) {
    gPipeIn = nil;
    gPipeOut = nil;
    [gInterface destroy];
    gInterface = nil;
}

static BOOL openUSB(void) {
    NSError *error = nil;
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 3;
    int devices = 0;
    io_service_t device = copyDeviceService(&devices);
    if (!device) {
        return fail(devices ? @"several" : @"offline",
                    devices ? @"Plusieurs DS-720D sont branchés ; n'en laisser qu'un."
                            : @"Aucun Brother DS-720D branché.");
    }
    IOObjectRelease(device);
    BOOL serviceTried = NO;
    do {
        int count = 0;
        io_service_t service = copyInterfaceService(&count);
        if (service) {
            NSString *client = attachedClientClass(service);
            if (client) {
                IOObjectRelease(service);
                debug(@"interface_client", client);
                if ([client rangeOfString:@"MassStorage"].location != NSNotFound) {
                    // Service d'autorisation installé : il libère le scanner sans mot de passe.
                    // (Il ne connaît que le DS-720D.)
                    if (!serviceTried && gProductID == kProductID) {
                        serviceTried = YES;
                        if (requestServicePrepare()) {
                            deadline = NSProcessInfo.processInfo.systemUptime + 5;
                            usleep(200000);
                            continue;
                        }
                    }
                    return fail(@"needs_prepare",
                                @"Le pilote de stockage de macOS tient le scanner. Lancer d'abord l'étape administrateur.");
                }
                return fail(@"in_use", [NSString stringWithFormat:@"Le scanner est utilisé par un autre programme (%@).", client]);
            }
            gInterface = [[IOUSBHostInterface alloc] initWithIOService:service
                                                              options:IOUSBHostObjectInitOptionsNone
                                                                queue:nil
                                                                error:&error
                                                      interestHandler:nil];
            IOObjectRelease(service);
            if (gInterface) break;
            NSInteger code = error.code;
            if (code == (NSInteger)(int32_t)kIOReturnNotPrivileged || code == (NSInteger)(int32_t)kIOReturnNotPermitted) break;
        }
        usleep(100000);
    } while (NSProcessInfo.processInfo.systemUptime < deadline);

    if (!gInterface) {
        NSInteger code = error.code;
        if (code == (NSInteger)(int32_t)kIOReturnNotPrivileged || code == (NSInteger)(int32_t)kIOReturnNotPermitted) {
            return fail(@"denied", [NSString stringWithFormat:@"macOS refuse l'accès au scanner : %@", error.localizedDescription]);
        }
        if (code == (NSInteger)(int32_t)kIOReturnExclusiveAccess) {
            return fail(@"in_use", @"Le scanner est déjà utilisé par un autre programme.");
        }
        return fail(@"open", [NSString stringWithFormat:@"Interface USB du scanner indisponible : %@",
                              error.localizedDescription ?: @"introuvable"]);
    }

    const IOUSBInterfaceDescriptor *iface = gInterface.interfaceDescriptor;
    if (!iface || iface->bInterfaceClass != 8 || iface->bInterfaceSubClass != 6 || iface->bInterfaceProtocol != 0x50) {
        closeUSB();
        return fail(@"open", @"Interface USB inattendue ; aucune commande envoyée.");
    }
    const IOUSBEndpointDescriptor *endpoint = NULL;
    while ((endpoint = IOUSBGetNextEndpointDescriptor(gInterface.configurationDescriptor, iface,
                                                      (const IOUSBDescriptorHeader *)endpoint))) {
        if ((endpoint->bmAttributes & 3) != 2) continue;      // canaux « bulk » uniquement
        IOUSBHostPipe *pipe = [gInterface copyPipeWithAddress:endpoint->bEndpointAddress error:&error];
        if (!pipe) continue;
        if (endpoint->bEndpointAddress & 0x80) gPipeIn = pipe; else gPipeOut = pipe;
    }
    if (!gPipeIn || !gPipeOut) {
        closeUSB();
        return fail(@"open", @"Canaux USB du scanner introuvables.");
    }
    gPoisoned = NO;
    return YES;
}

// Une transaction complète : commande, données dans un seul sens, état.
// Longueur exacte exigée dans les deux sens.
static BOOL transact(const uint8_t *cdb, size_t cdbLength,
                     uint8_t *input, size_t inputLength,
                     const uint8_t *output, size_t outputLength) {
    if (gPoisoned || !gInterface) return fail(@"usb", @"Session USB fermée.");
    size_t length = inputLength ? inputLength : outputLength;
    if (length > 65536 || (inputLength && outputLength) || !cdbLength || cdbLength > 16) {
        return fail(@"usb", @"Commande USB invalide (longueur ou sens).");
    }
    uint8_t cbw[31] = {0};
    uint32_t tag = ++gTag;
    memcpy(cbw, "USBC", 4);
    writeLE32(cbw + 4, tag);
    writeLE32(cbw + 8, (uint32_t)length);
    cbw[12] = inputLength ? 0x80 : 0;
    cbw[14] = (uint8_t)cdbLength;
    memcpy(cbw + 15, cdb, cdbLength);

    NSError *error = nil;
    NSUInteger done = 0;
    NSMutableData *wrapper = [NSMutableData dataWithBytes:cbw length:sizeof cbw];
    if (![gPipeOut sendIORequestWithData:wrapper bytesTransferred:&done completionTimeout:5 error:&error] || done != sizeof cbw) {
        gPoisoned = YES;
        return fail(@"usb", [NSString stringWithFormat:@"Envoi de la commande USB impossible : %@",
                                  error.localizedDescription ?: @"écriture partielle"]);
    }

    done = 0;
    NSMutableData *data = nil;
    if (length) {
        data = inputLength ? [NSMutableData dataWithLength:inputLength]
                           : [NSMutableData dataWithBytes:output length:outputLength];
        IOUSBHostPipe *pipe = inputLength ? gPipeIn : gPipeOut;
        NSError *dataError = nil;
        if (![pipe sendIORequestWithData:data bytesTransferred:&done completionTimeout:20 error:&dataError]) {
            // Un blocage (« stall ») est une réponse normale à une commande refusée.
            if (dataError.code != (NSInteger)(int32_t)kIOUSBPipeStalled || ![pipe clearStallWithError:&error]) {
                gPoisoned = YES;
                return fail(@"usb", [NSString stringWithFormat:@"Transfert USB interrompu : %@",
                                          dataError.localizedDescription]);
            }
        }
    }

    NSUInteger statusLength = 0;
    NSMutableData *status = [NSMutableData dataWithLength:13];
    if (![gPipeIn sendIORequestWithData:status bytesTransferred:&statusLength completionTimeout:5 error:&error]) {
        gPoisoned = YES;
        return fail(@"usb", [NSString stringWithFormat:@"Pas d'état USB en retour : %@", error.localizedDescription]);
    }
    const uint8_t *csw = status.bytes;
    if (statusLength != 13 || memcmp(csw, "USBS", 4) || readLE32(csw + 4) != tag || csw[12] > 2 ||
        readLE32(csw + 8) > length) {
        gPoisoned = YES;
        return fail(@"usb", @"État USB malformé.");
    }
    uint32_t residue = readLE32(csw + 8);
    if (csw[12] == 2) { gPoisoned = YES; return fail(@"usb", @"Erreur de phase USB."); }
    if (csw[12] == 1) {
        return fail(@"usb", [NSString stringWithFormat:@"Commande refusée par le scanner (cdb %@).", hex(cdb, cdbLength)]);
    }
    if (length - residue != done || done != length) {
        return fail(@"usb", [NSString stringWithFormat:@"Transfert USB incomplet (%lu sur %zu octets).",
                                  (unsigned long)done, length]);
    }
    if (inputLength) memcpy(input, data.bytes, inputLength);
    return YES;
}

// MARK: - Pont Novatek « NOVA »

static BOOL gCleanup = NO;               // pendant le nettoyage, l'annulation est ignorée
static NSTimeInterval gDeadline = 0;     // échéance de l'acquisition en cours, 0 = aucune

static NSTimeInterval now(void) { return NSProcessInfo.processInfo.systemUptime; }

static BOOL bridge(uint8_t group, uint8_t action, uint8_t channel,
                   uint8_t *input, size_t inputLength, const uint8_t *output, size_t outputLength) {
    if (!gCleanup && gDeadline && now() > gDeadline) return fail(@"timeout", @"Le scanner n'a pas terminé dans le délai prévu.");
    uint8_t cdb[16] = {0};
    cdb[0] = 0xc5;
    cdb[1] = 0x07;
    writeBE32(cdb + 6, (uint32_t)(inputLength ? inputLength : outputLength));
    cdb[10] = group;
    cdb[11] = action;
    cdb[12] = channel;
    return transact(cdb, sizeof cdb, input, inputLength, output, outputLength);
}

// Actions de service (groupe ff) : 3 = verrou posé ?, 4 = prêt ?, 5 = prendre, 6 = rendre.
static BOOL service(uint8_t action, BOOL *value) {
    uint8_t reply[16];
    if (!bridge(0xff, action, 0, reply, sizeof reply, NULL, 0)) return NO;
    if (readLE32(reply) != 16) return fail(@"usb", @"Réponse de service du pont malformée.");
    *value = readLE32(reply + 8) != 0;
    return YES;
}

static BOOL waitReady(void) {
    NSTimeInterval deadline = now() + 5;
    do {
        BOOL ready = NO;
        if (!service(4, &ready)) return NO;
        if (ready) return YES;
        usleep(10000);
    } while (now() < deadline);
    return fail(@"timeout", @"Le pont du scanner ne répond pas.");
}

static BOOL claim(void) {
    BOOL value = NO;
    if (!waitReady() || !service(3, &value)) return NO;
    // On ne force jamais un verrou posé par quelqu'un d'autre.
    if (value) return fail(@"locked", @"Le scanner est verrouillé par une opération précédente. Le débrancher puis le rebrancher.");
    if (!service(5, &value)) return NO;
    return value ? YES : fail(@"locked", @"Le scanner a refusé le verrou de transaction.");
}

static BOOL releaseClaim(void) {
    BOOL previous = gCleanup;
    gCleanup = YES;          // on rend toujours notre verrou, même après annulation
    BOOL value = NO;
    BOOL ok = waitReady() && service(6, &value);
    gCleanup = previous;
    if (!ok) return NO;
    return value ? YES : fail(@"locked", @"Le scanner a refusé de rendre le verrou.");
}

static BOOL writeChannel(uint8_t channel, const uint8_t *bytes, size_t length) {
    if (!claim()) return NO;
    BOOL ok = bridge(2, 3, channel, NULL, 0, bytes, length);
    BOOL released = releaseClaim();
    return ok && released;
}

static BOOL readChannel(uint8_t channel, uint8_t *bytes, size_t length) {
    if (!claim()) return NO;
    BOOL ok = bridge(2, 1, channel, bytes, length, NULL, 0) && waitReady() &&
              bridge(2, 2, channel, bytes, length, NULL, 0);
    BOOL released = releaseClaim();
    return ok && released;
}

// Commande scanner de 10 octets, données éventuelles dans un seul sens, puis état.
// *status reçoit l'état du scanner (0 = OK) ; s'il est NULL, tout état non nul est une erreur.
static BOOL scannerCommand(const uint8_t command[10], uint8_t *input, size_t inputLength,
                           const uint8_t *output, size_t outputLength, uint32_t *status) {
    if (inputLength > 65536 || outputLength > 65526 || (inputLength && outputLength)) {
        return fail(@"usb", @"Commande scanner invalide.");
    }
    static uint8_t packet[65536];
    memcpy(packet, command, 10);
    if (outputLength) memcpy(packet + 10, output, outputLength);
    if (!writeChannel(0, packet, 10 + outputLength)) return NO;
    if (inputLength && !readChannel(0, input, inputLength)) return NO;
    uint8_t raw[4];
    if (!readChannel(1, raw, sizeof raw)) return NO;
    uint32_t code = readLE32(raw);
    if (status) { *status = code; return YES; }
    if (code) {
        return fail(@"device", [NSString stringWithFormat:@"Le scanner a répondu une erreur (commande %02x, état 0x%08x).",
                                command[0], code]);
    }
    return YES;
}

static BOOL simpleCommand(uint8_t opcode) {
    uint8_t command[10] = { opcode };
    return scannerCommand(command, NULL, 0, NULL, 0, NULL);
}

// MARK: - Identification (aucun mouvement de moteur)

static NSString *gFirmware = nil;

static BOOL identify(void) {
    uint8_t magic[4], vendor[2], product[2];
    if (!bridge(0xff, 2, 0, magic, sizeof magic, NULL, 0)) return NO;
    if (memcmp(magic, "NOVA", 4)) return fail(@"identity", @"Ce scanner n'utilise pas le pont attendu ; aucune commande envoyée.");
    if (!readChannel(3, vendor, sizeof vendor) || !readChannel(4, product, sizeof product)) return NO;
    if (vendor[0] != 0x04 || vendor[1] != 0xf9 || product[0] != 0x60 || product[1] != 0xe2) {
        return fail(@"identity", @"Identité du pont inattendue.");
    }
    uint8_t command[10] = { 0x12, 0, 0, 0, 5 };
    uint8_t inquiry[255];
    if (!scannerCommand(command, inquiry, 5, NULL, 0, NULL)) return NO;
    unsigned length = (unsigned)inquiry[4] + 5;
    if (length > 255) length = 255;
    if (length < 36) return fail(@"identity", @"Réponse d'identité trop courte.");
    command[4] = (uint8_t)length;
    if (!scannerCommand(command, inquiry, length, NULL, 0, NULL)) return NO;
    debug(@"inquiry", hex(inquiry, length));
    if (memcmp(inquiry + 8, "BROTHER ", 8) || memcmp(inquiry + 16, "DS-720D", 7)) {
        return fail(@"identity", @"Modèle de scanner inattendu.");
    }
    gFirmware = [[[NSString alloc] initWithBytes:inquiry + 32 length:4 encoding:NSASCIIStringEncoding]
                 stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    return YES;
}

// Détail de la dernière erreur du scanner (commande 03, « request sense »).
static void reportSense(void) {
    BOOL previous = gCleanup;
    gCleanup = YES;
    NSString *failure = gFailure, *code = gFailureCode;
    uint8_t command[10] = { 0x03, 0, 0, 0, 22 }, sense[22];
    uint32_t status = 0;
    if (scannerCommand(command, sense, sizeof sense, NULL, 0, &status)) debug(@"sense", hex(sense, sizeof sense));
    gFailure = failure;
    gFailureCode = code;
    gCleanup = previous;
}

// Présence de papier : commande Avision standard 08 (« media check »), un octet,
// bit 0 = feuille présente. Le DS-720D (firmware 0.27) l'accepte.
// Retour : 1 = papier, 0 = pas de papier, -1 = commande non comprise.
static int mediaCheck(void) {
    uint8_t command[10] = { 0x08, 0, 0, 0, 1 }, reply[1] = {0};
    uint32_t status = 0;
    NSString *failure = gFailure, *code = gFailureCode;
    BOOL ok = scannerCommand(command, reply, sizeof reply, NULL, 0, &status);
    static int lastReply = -1;
    if (lastReply != reply[0]) {
        lastReply = reply[0];
        debug(@"media_check", [NSString stringWithFormat:@"ok=%d status=0x%08x reply=%02x", ok, status, reply[0]]);
    }
    if (!ok || status) {
        gFailure = failure;
        gFailureCode = code;
        return -1;
    }
    return reply[0] & 1;
}

// MARK: - Acquisition d'une feuille

// Fenêtre de scan native : 300 dpi, 2592 pixels, RVB 8 bits, recto verso.
// C'est le seul réglage validé sur ce modèle ; les autres modes et résolutions
// sont calculés ensuite par logiciel.
static void nativeWindow(uint8_t out[79]) {
    memset(out, 0, 79);
    writeBE16(out + 6, 71);                         // longueur du descripteur
    uint8_t *d = out + 8;
    writeBE16(d + 2, kNativeDPI);
    writeBE16(d + 4, kNativeDPI);
    writeBE32(d + 14, kNativeWidth * 4);            // largeur en 1/1200 de pouce
    writeBE32(d + 18, kMaxRowsPerFace * 4);         // hauteur maximale
    d[22] = d[23] = d[24] = 128;                    // luminosité, seuil, contraste neutres
    d[25] = 5;                                      // composition : RVB
    d[26] = 8;                                      // bits par composante
    d[29] = 3;
    d[40] = 0xff; d[41] = 0x1d; d[42] = 0xe0; d[43] = 0xff;
    writeBE16(d + 45, kBytesPerLine);
    writeBE16(d + 47, kMaxRowsPerFace * 2);
    d[49] = 0x10;
    writeBE16(d + 51, 100);
    writeBE16(d + 53, 100);
    writeBE16(d + 55, 100);
    d[57] = 0x10;                                   // source : recto verso
    d[61] = 11;                                     // lignes de fond
}

// Lit un bloc d'image. *length = octets reçus, *end = fin de feuille.
static BOOL readImageBlock(uint8_t *buffer, size_t *length, BOOL *end) {
    uint32_t requested = kBlockBytes;
    uint8_t command[10] = { 0x28, 0, 0, 0, 0x0a, 0x0d };
    command[6] = (uint8_t)(requested >> 16);
    command[7] = (uint8_t)(requested >> 8);
    command[8] = (uint8_t)requested;
    if (!writeChannel(0, command, sizeof command)) return NO;

    // Le canal 2 décrit le bloc disponible : six mots de 32 bits.
    // mot 0 : 1 = données, 3 = fin de feuille ; mots 3 × 4 : taille ; mot 5 : adresse mémoire.
    uint8_t metadata[24];
    uint32_t w[6] = {0};
    NSTimeInterval deadline = now() + 15;
    do {
        if (!readChannel(2, metadata, sizeof metadata)) return NO;
        for (int i = 0; i < 6; i++) w[i] = readLE32(metadata + 4 * i);
        if (w[0] && !(w[0] == 1 && !w[5])) break;
        usleep(10000);
    } while (now() < deadline);

    uint64_t size = (uint64_t)w[3] * w[4];
    if ((w[0] != 1 && w[0] != 3) || size > requested || (size && (w[3] != kNativeWidth || w[4] % 3)) ||
        (!size && w[0] != 3) || (w[5] & 3) || w[5] > UINT32_MAX - size) {
        return fail(@"usb", [NSString stringWithFormat:@"Description d'image inattendue (%u %u %u %u %u 0x%x).",
                                  w[0], w[1], w[2], w[3], w[4], w[5]]);
    }
    for (uint32_t offset = 0; offset < size;) {
        uint32_t chunk = (uint32_t)(size - offset);
        if (chunk > 65536) chunk = 65536;
        uint8_t cdb[16] = { 0xc3, 0x07 };
        writeBE32(cdb + 2, w[5] + offset);
        writeBE32(cdb + 6, chunk);
        if (!transact(cdb, sizeof cdb, buffer + offset, chunk, NULL, 0)) return NO;
        offset += chunk;
    }
    uint8_t raw[4];
    if (!readChannel(1, raw, sizeof raw)) return NO;
    if (readLE32(raw)) {
        return fail(@"device", [NSString stringWithFormat:@"Erreur du scanner pendant la lecture (0x%08x).", readLE32(raw)]);
    }
    *length = (size_t)size;
    *end = w[0] == 3;
    return YES;
}

// Numérise une feuille. Renvoie les données brutes (lignes de 7776 octets,
// plans R, V, B, bandes recto/verso alternées), ou nil en cas d'échec.
static NSMutableData *captureSheet(void) {
    gDeadline = now() + 150;
    gCleanup = NO;
    BOOL reserved = NO, started = NO, ok = NO;
    NSMutableData *raw = [NSMutableData data];
    uint8_t *block = malloc(kBlockBytes);
    if (!block) { fail(@"memory", @"Mémoire insuffisante."); return nil; }

    do {
        if (!simpleCommand(0x00)) break;                         // scanner prêt ?

        // Éclairage : 0 = éteint (on l'allume), 1 = prêt.
        uint8_t lightQuery[10] = { 0x28, 0, 0xa0, 0, 0x0a, 0x0d, 0, 0, 2 }, light[2];
        if (!scannerCommand(lightQuery, light, sizeof light, NULL, 0, NULL)) break;
        debug(@"light", hex(light, sizeof light));
        if (light[0] == 0) {
            uint8_t lightOn[10] = { 0x2a, 0, 0xa0, 0, 0, 0, 0, 0, 1 }, on = 1;
            if (!scannerCommand(lightOn, NULL, 0, &on, 1, NULL)) break;
        } else if (light[0] != 1) {
            fail(@"device", @"L'éclairage du scanner n'est pas prêt.");
            break;
        }

        // Étalonnage : le scanner doit déjà être étalonné (drapeaux 03).
        uint8_t formatQuery[10] = { 0x28, 0, 0x60, 0, 0x0a, 0x0d, 0, 0, 32 }, calibration[32];
        if (!scannerCommand(formatQuery, calibration, sizeof calibration, NULL, 0, NULL)) break;
        debug(@"calibration", hex(calibration, sizeof calibration));
        // Octets 9-10 : blanc visé (rouge) ; 15-16 : noir visé (rouge).
        int whiteTarget = (calibration[9] << 8) | calibration[10], darkTarget = (calibration[15] << 8) | calibration[16];
        if (whiteTarget >= 120 && whiteTarget <= 255 && darkTarget >= 0 && darkTarget < 60) {
            gWhiteTarget = whiteTarget;
            gDarkTarget = darkTarget;
        }
        if ((calibration[4] & 3) != 3) {
            fail(@"calibration", @"Le scanner demande un étalonnage ; aucun scan lancé.");
            break;
        }

        uint8_t window[79], setWindow[10] = { 0x24 };
        nativeWindow(window);
        setWindow[8] = sizeof window;
        if (!scannerCommand(setWindow, NULL, 0, window, sizeof window, NULL)) break;
        if (!simpleCommand(0x16)) break;                         // réserver
        reserved = YES;
        uint8_t start[10] = { 0x1b, 0, 0, 0, 0, 0xc0 };
        if (!scannerCommand(start, NULL, 0, NULL, 0, NULL)) break;   // démarrer
        started = YES;

        BOOL announced = NO;
        for (int blocks = 0; blocks < kMaxBlocks; blocks++) {
            size_t size = 0;
            BOOL end = NO;
            if (!readImageBlock(block, &size, &end)) break;
            if (size > kMaxCaptureBytes - raw.length) { fail(@"usb", @"Image trop volumineuse."); break; }
            if (size) {
                // Annoncé pour la première feuille seulement : ensuite l'app reste sur
                // « insérez la feuille suivante, ou cliquez sur Terminer ».
                if (!announced && gSheetsDone == 0) emit(@{ @"event": @"scanning" });
                announced = YES;
                [raw appendBytes:block length:size];
            }
            if (end) { ok = raw.length > 0; break; }
        }
        if (!ok && !gFailure) fail(@"empty", @"Le scanner n'a renvoyé aucune image.");
    } while (0);

    if (!ok) reportSense();
    // Toujours arrêter le moteur et libérer le scanner, même après une erreur.
    gCleanup = YES;
    NSString *failure = gFailure, *code = gFailureCode;
    if (started && !simpleCommand(0x1b)) ok = NO;
    if (reserved && !simpleCommand(0x17)) ok = NO;
    if (failure) { gFailure = failure; gFailureCode = code; }
    gCleanup = NO;
    gDeadline = 0;
    free(block);
    return ok ? raw : nil;
}

// MARK: - Image

// Extrait une face des données brutes : lignes RVB entrelacées, verso remis à l'endroit.
static NSMutableData *extractSide(NSData *raw, int side, size_t *rowsOut) {
    size_t rows = raw.length / kBytesPerLine, height = 0;
    for (size_t y = 0; y < rows; y++) height += (int)((y / kStripeRows) % 2) == side;
    *rowsOut = height;
    if (!height) return nil;
    NSMutableData *rgb = [NSMutableData dataWithLength:height * kBytesPerLine];
    const uint8_t *source = raw.bytes;
    uint8_t *target = rgb.mutableBytes;
    size_t line = 0;
    for (size_t y = 0; y < rows; y++) {
        if ((int)((y / kStripeRows) % 2) != side) continue;
        const uint8_t *src = source + y * kBytesPerLine;
        uint8_t *dst = target + line++ * kBytesPerLine;
        for (size_t x = 0; x < kNativeWidth; x++) {
            size_t sx = side ? kNativeWidth - 1 - x : x;      // le capteur verso lit en miroir
            dst[3 * x] = src[sx];
            dst[3 * x + 1] = src[kNativeWidth + sx];
            dst[3 * x + 2] = src[2 * kNativeWidth + sx];
        }
    }
    return rgb;
}

// Recadre sur la feuille. Le fond du scanner est noir (≈ 1 à 8), le papier clair.
// Une ligne ou colonne fait partie de la feuille si au moins 5 % de ses pixels
// sont nettement plus clairs que le fond. Renvoie NO si aucune feuille visible.
static BOOL findPaper(const uint8_t *rgb, size_t width, size_t height,
                      size_t *left, size_t *top, size_t *cropWidth, size_t *cropHeight) {
    enum { kPaperLevel = 50, kInset = 4 };
    size_t *columns = calloc(width, sizeof(size_t));
    if (!columns) return NO;
    long first = -1, last = -1;
    for (size_t y = 0; y < height; y++) {
        const uint8_t *row = rgb + y * width * 3;
        size_t bright = 0;
        for (size_t x = 0; x < width; x++) {
            if (row[3 * x + 1] > kPaperLevel) { bright++; columns[x]++; }
        }
        if (bright * 20 >= width) { if (first < 0) first = (long)y; last = (long)y; }
    }
    long firstColumn = -1, lastColumn = -1;
    if (first >= 0) {
        size_t paperRows = (size_t)(last - first + 1);
        for (size_t x = 0; x < width; x++) {
            if (columns[x] * 20 >= paperRows) { if (firstColumn < 0) firstColumn = (long)x; lastColumn = (long)x; }
        }
    }
    free(columns);
    if (first < 0 || firstColumn < 0) return NO;
    // Les bords de la feuille sont dégradés sur 3 ou 4 pixels : on les rogne.
    first += kInset; last -= kInset; firstColumn += kInset; lastColumn -= kInset;
    if (last - first < 16 || lastColumn - firstColumn < 16) return NO;
    *left = (size_t)firstColumn;
    *top = (size_t)first;
    *cropWidth = (size_t)(lastColumn - firstColumn + 1);
    *cropHeight = (size_t)(last - first + 1);
    return YES;
}

// Recadre et corrige les niveaux : le papier sort gris bleuté du capteur
// (≈ 170 sur 255), on le ramène au blanc, canal par canal.
// Le blanc est mesuré sur la page (95e centile) mais borné autour de la
// référence du scanner, pour ne pas surexposer une photo ou une page sombre.
static NSMutableData *cleanSide(NSData *source, size_t width, size_t height, size_t *outWidth, size_t *outHeight) {
    size_t left = 0, top = 0, cropWidth = 0, cropHeight = 0;
    const uint8_t *rgb = source.bytes;
    if (!findPaper(rgb, width, height, &left, &top, &cropWidth, &cropHeight)) return nil;

    uint8_t lut[3][256];
    for (int channel = 0; channel < 3; channel++) {
        size_t histogram[256] = {0}, total = 0;
        for (size_t y = top; y < top + cropHeight; y += 4) {
            const uint8_t *row = rgb + (y * width + left) * 3 + channel;
            for (size_t x = 0; x < cropWidth; x += 4) { histogram[row[3 * x]]++; total++; }
        }
        size_t seen = 0;
        int white = 255;
        for (int v = 0; v < 256; v++) {
            seen += histogram[v];
            if (seen * 100 >= total * 95) { white = v; break; }
        }
        int lowest = gWhiteTarget * 85 / 100, highest = gWhiteTarget * 105 / 100;
        if (white < lowest) white = lowest;
        if (white > highest) white = highest;
        int black = gDarkTarget;
        for (int v = 0; v < 256; v++) {
            int out = (v - black) * 255 / (white - black);
            lut[channel][v] = (uint8_t)(out < 0 ? 0 : out > 255 ? 255 : out);
        }
    }

    NSMutableData *result = [NSMutableData dataWithLength:cropWidth * cropHeight * 3];
    uint8_t *target = result.mutableBytes;
    for (size_t y = 0; y < cropHeight; y++) {
        const uint8_t *src = rgb + ((top + y) * width + left) * 3;
        uint8_t *dst = target + y * cropWidth * 3;
        for (size_t x = 0; x < cropWidth; x++) {
            dst[3 * x] = lut[0][src[3 * x]];
            dst[3 * x + 1] = lut[1][src[3 * x + 1]];
            dst[3 * x + 2] = lut[2][src[3 * x + 2]];
        }
    }
    *outWidth = cropWidth;
    *outHeight = cropHeight;
    return result;
}

// Redimensionne une image RVB 8 bits (interpolation de qualité).
static NSMutableData *resampleRGB(NSData *rgb, size_t width, size_t height, size_t newWidth, size_t newHeight) {
    NSMutableData *rgbx = [NSMutableData dataWithLength:width * height * 4];
    const uint8_t *s = rgb.bytes;
    uint8_t *x = rgbx.mutableBytes;
    for (size_t i = 0; i < width * height; i++) { x[4 * i] = s[3 * i]; x[4 * i + 1] = s[3 * i + 1]; x[4 * i + 2] = s[3 * i + 2]; x[4 * i + 3] = 255; }
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)rgbx);
    CGImageRef image = CGImageCreate(width, height, 8, 32, width * 4, space,
                                     (CGBitmapInfo)kCGImageAlphaNoneSkipLast, provider, NULL, true, kCGRenderingIntentDefault);
    NSMutableData *scaled = [NSMutableData dataWithLength:newWidth * newHeight * 4];
    CGContextRef context = CGBitmapContextCreate(scaled.mutableBytes, newWidth, newHeight, 8, newWidth * 4, space,
                                                 (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    NSMutableData *result = nil;
    if (image && context) {
        CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
        CGContextDrawImage(context, CGRectMake(0, 0, newWidth, newHeight), image);
        result = [NSMutableData dataWithLength:newWidth * newHeight * 3];
        const uint8_t *p = scaled.bytes;
        uint8_t *r = result.mutableBytes;
        for (size_t i = 0; i < newWidth * newHeight; i++) { r[3 * i] = p[4 * i]; r[3 * i + 1] = p[4 * i + 1]; r[3 * i + 2] = p[4 * i + 2]; }
    }
    if (context) CGContextRelease(context);
    if (image) CGImageRelease(image);
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(space);
    return result;
}

static NSMutableData *toGray(NSData *rgb, size_t pixels) {
    NSMutableData *gray = [NSMutableData dataWithLength:pixels];
    const uint8_t *s = rgb.bytes;
    uint8_t *g = gray.mutableBytes;
    for (size_t i = 0; i < pixels; i++) g[i] = (uint8_t)((77 * s[3 * i] + 150 * s[3 * i + 1] + 29 * s[3 * i + 2]) >> 8);
    return gray;
}

// Noir et blanc 1 bit, seuil automatique (méthode d'Otsu). Bit à 1 = blanc.
static NSMutableData *toBilevel(NSData *gray, size_t width, size_t height, size_t *bytesPerRow) {
    const uint8_t *g = gray.bytes;
    size_t histogram[256] = {0}, total = width * height;
    for (size_t i = 0; i < total; i++) histogram[g[i]]++;
    double sum = 0, sumBackground = 0, best = -1;
    for (int i = 0; i < 256; i++) sum += (double)i * histogram[i];
    size_t weightBackground = 0;
    int threshold = 128;
    for (int t = 0; t < 256; t++) {
        weightBackground += histogram[t];
        if (!weightBackground) continue;
        size_t weightForeground = total - weightBackground;
        if (!weightForeground) break;
        sumBackground += (double)t * histogram[t];
        double meanB = sumBackground / weightBackground, meanF = (sum - sumBackground) / weightForeground;
        double between = (double)weightBackground * weightForeground * (meanB - meanF) * (meanB - meanF);
        if (between > best) { best = between; threshold = t; }
    }
    size_t rowBytes = (width + 7) / 8;
    *bytesPerRow = rowBytes;
    NSMutableData *bits = [NSMutableData dataWithLength:rowBytes * height];
    uint8_t *b = bits.mutableBytes;
    for (size_t y = 0; y < height; y++)
        for (size_t x = 0; x < width; x++)
            if (g[y * width + x] > threshold) b[y * rowBytes + x / 8] |= (uint8_t)(0x80 >> (x % 8));
    return bits;
}

static BOOL writePNG(NSData *pixels, size_t width, size_t height, size_t bytesPerRow,
                     int bitsPerPixel, double dpi, NSString *path) {
    size_t bitsPerComponent = (bitsPerPixel == 1) ? 1 : 8;
    CGColorSpaceRef space = (bitsPerPixel == 24) ? CGColorSpaceCreateWithName(kCGColorSpaceSRGB)
                                                 : CGColorSpaceCreateDeviceGray();
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)pixels);
    CGImageRef image = CGImageCreate(width, height, bitsPerComponent, bitsPerPixel, bytesPerRow, space,
                                     (CGBitmapInfo)kCGImageAlphaNone, provider, NULL, false, kCGRenderingIntentDefault);
    BOOL ok = NO;
    if (image) {
        CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path],
                                                                    CFSTR("public.png"), 1, NULL);
        if (dest) {
            NSDictionary *props = @{ (__bridge NSString *)kCGImagePropertyDPIWidth: @(dpi),
                                     (__bridge NSString *)kCGImagePropertyDPIHeight: @(dpi) };
            CGImageDestinationAddImage(dest, image, (__bridge CFDictionaryRef)props);
            ok = CGImageDestinationFinalize(dest);
            CFRelease(dest);
        }
        CGImageRelease(image);
    }
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(space);
    return ok;
}

static BOOL gPlain = NO;     // --plain : image du capteur telle quelle (mise au point)

// Convertit une face au mode et à la résolution demandés, l'écrit et l'annonce.
// Une face sans feuille visible (image entièrement noire) est ignorée.
static BOOL deliverSide(NSData *rgb, size_t rows, NSString *mode, int dpi, NSString *outDir) {
    size_t width = kNativeWidth, height = rows;
    if (!gPlain) {
        rgb = cleanSide(rgb, width, height, &width, &height);
        if (!rgb) { debug(@"no_paper_in_image", @""); return YES; }
    }
    if (dpi != kNativeDPI) {
        size_t newWidth = (size_t)llround((double)width * dpi / kNativeDPI);
        size_t newHeight = (size_t)llround((double)height * dpi / kNativeDPI);
        if (!newWidth || !newHeight) return fail(@"format", @"Image vide après redimensionnement.");
        rgb = resampleRGB(rgb, width, height, newWidth, newHeight);
        if (!rgb) return fail(@"format", @"Redimensionnement impossible.");
        width = newWidth;
        height = newHeight;
    }
    NSData *pixels = rgb;
    size_t bytesPerRow = width * 3;
    int bitsPerPixel = 24;
    if (![mode isEqualToString:@"color"]) {
        pixels = toGray(rgb, width * height);
        bytesPerRow = width;
        bitsPerPixel = 8;
        if ([mode isEqualToString:@"bw"]) {
            pixels = toBilevel(pixels, width, height, &bytesPerRow);
            bitsPerPixel = 1;
        }
    }
    NSString *path = [outDir stringByAppendingPathComponent:[NSString stringWithFormat:@"page-%04d.png", gPagesDone + 1]];
    if (!writePNG(pixels, width, height, bytesPerRow, bitsPerPixel, dpi, path)) {
        return fail(@"write", [NSString stringWithFormat:@"Écriture impossible : %@", path]);
    }
    gPagesDone++;
    emit(@{ @"event": @"page", @"path": path, @"width": @(width), @"height": @(height),
            @"bitsPerPixel": @(bitsPerPixel), @"dpi": @(dpi) });
    return YES;
}

// MARK: - Commandes

static void emitFailure(void) {
    emitError(gFailureCode ?: @"usb", gFailure ?: @"Erreur inconnue.");
}

static int runStatus(BOOL withMedia) {
    if (!openUSB()) { emitFailure(); return 1; }
    BOOL ok = identify();
    int media = -1;
    if (ok && withMedia) media = mediaCheck();
    closeUSB();
    if (!ok) { emitFailure(); return 1; }
    NSMutableDictionary *event = [@{ @"event": @"status", @"name": @"Brother DS-720D", @"duplex": @YES,
                                     @"engine": @"native", @"firmware": gFirmware ?: @"" } mutableCopy];
    if (media >= 0) event[@"paperLoaded"] = (media == 1) ? @YES : @NO;
    emit(event);
    return 0;
}

// Attend qu'une feuille soit présentée. 1 = feuille, 0 = délai dépassé ou arrêt
// demandé, -1 = le scanner ne sait pas répondre (on tentera le scan quand même).
static int waitForPaper(NSTimeInterval seconds) {
    NSTimeInterval deadline = now() + seconds;
    do {
        int media = mediaCheck();
        if (media != 0) return media;
        if (gCancel) return 0;
        usleep(300000);
    } while (now() < deadline);
    return 0;
}

static int runScan(NSString *mode, int dpi, BOOL duplex, int sheets, int waitSeconds, BOOL keepRaw, NSString *outDir) {
    NSError *error = nil;
    if (![NSFileManager.defaultManager createDirectoryAtPath:outDir withIntermediateDirectories:YES
                                                  attributes:nil error:&error]) {
        emitError(@"write", [NSString stringWithFormat:@"Dossier de sortie inutilisable : %@", error.localizedDescription]);
        return 1;
    }
    emit(@{ @"event": @"opening" });
    if (!openUSB()) { emitFailure(); return 1; }
    if (!identify()) { closeUSB(); emitFailure(); return 1; }

    int done = 0;
    BOOL failed = NO;
    while (!gCancel && (sheets <= 0 || done < sheets)) {
        if (done == 0) emit(@{ @"event": @"waiting_paper" });
        clearFailure();
        // Première feuille : délai demandé. Suivantes : la session reste ouverte
        // jusqu'à « Terminer », ou se clôt seule après dix minutes sans papier.
        int paper = waitForPaper(done == 0 ? waitSeconds : 600);
        if (gPoisoned) { fail(@"usb", @"Liaison USB perdue."); failed = YES; break; }
        if (paper == 0) {
            if (done == 0 && !gCancel) { fail(@"no_paper", @"Aucune feuille détectée dans le scanner."); failed = YES; }
            break;
        }
        NSMutableData *raw = captureSheet();
        if (!raw) { failed = YES; break; }
        done++;
        gSheetsDone = done;
        debug(@"capture", [NSString stringWithFormat:@"%lu octets, %lu lignes", (unsigned long)raw.length,
                           (unsigned long)(raw.length / kBytesPerLine)]);
        if (keepRaw) {
            NSString *rawPath = [outDir stringByAppendingPathComponent:[NSString stringWithFormat:@"sheet-%04d.raw", done]];
            [raw writeToFile:rawPath atomically:NO];
        }
        for (int side = 0; side < (duplex ? 2 : 1); side++) {
            @autoreleasepool {
                size_t rows = 0;
                NSMutableData *rgb = extractSide(raw, side, &rows);
                if (!rgb) continue;
                if (!deliverSide(rgb, rows, mode, dpi, outDir)) { failed = YES; break; }
            }
        }
        if (failed) break;
    }
    closeUSB();

    if (failed && gPagesDone == 0) { emitFailure(); return 1; }
    if (failed) debug(@"stopped_on_error", gFailure ?: @"");
    if (gPagesDone == 0) { emitError(@"cancelled", @"Scan annulé."); return 1; }
    emit(@{ @"event": @"done", @"pages": @(gPagesDone), @"stopped": gCancel ? @YES : @NO });
    return 0;
}

// Retraite une capture brute enregistrée avec --raw : sert à mettre au point
// le traitement d'image sans repasser de feuille.
static int runDecode(NSString *rawPath, NSString *mode, int dpi, BOOL duplex, NSString *outDir) {
    NSData *raw = [NSData dataWithContentsOfFile:rawPath];
    if (!raw.length || raw.length % kBytesPerLine || raw.length > kMaxCaptureBytes) {
        emitError(@"format", @"Capture brute illisible ou de taille inattendue.");
        return 1;
    }
    [NSFileManager.defaultManager createDirectoryAtPath:outDir withIntermediateDirectories:YES attributes:nil error:NULL];
    for (int side = 0; side < (duplex ? 2 : 1); side++) {
        size_t rows = 0;
        NSMutableData *rgb = extractSide(raw, side, &rows);
        if (rgb && !deliverSide(rgb, rows, mode, dpi, outDir)) { emitFailure(); return 1; }
    }
    emit(@{ @"event": @"done", @"pages": @(gPagesDone), @"stopped": @NO });
    return 0;
}

// MARK: - Diagnostic (lecture seule)
//
// `novascan probe` relève ce qu'un scanner Brother DSmobile répond à des questions
// sans effet : identité, type de pont, format d'étalonnage, présence de papier.
// Aucune commande de mouvement, aucun réglage envoyé, rien d'écrit dans le scanner.
// Sert à savoir si un modèle autre que le DS-720D pourrait être pris en charge.
// Le rapport est en anglais : il est fait pour être collé dans une issue GitHub.
// Le numéro de série USB n'est pas relevé.

static void report(NSString *label, NSString *value) {
    printf("%-28s %s\n", label.UTF8String, value.UTF8String);
    fflush(stdout);
}

static NSString *failureText(void) {
    NSString *text = [NSString stringWithFormat:@"FAILED (%@: %@)", gFailureCode ?: @"?", gFailure ?: @"?"];
    clearFailure();
    return text;
}

static NSString *printable(const uint8_t *bytes, size_t length) {
    NSMutableString *s = [NSMutableString string];
    for (size_t i = 0; i < length; i++) [s appendFormat:@"%c", (bytes[i] >= 0x20 && bytes[i] < 0x7f) ? bytes[i] : '.'];
    return s;
}

static int runProbe(void) {
    printf("novascan probe - read-only diagnostic, no motor command, nothing written to the scanner\n");
    int found = selectAnyDSMobile();
    if (found == 0) { report(@"USB device:", @"no Brother DS-/MDS- scanner found"); return 1; }
    if (found > 1) { report(@"USB device:", @"several Brother DS-/MDS- scanners found; keep only one plugged in"); return 1; }
    report(@"USB device:", [NSString stringWithFormat:@"04f9:%04x \"%@\" bcdDevice 0x%04x", gProductID, gProbeName, gProbeRelease]);
    report(@"Supported model:", gProductID == kProductID ? @"yes (DS-720D)" : @"no (diagnostic only)");

    if (!openUSB()) {
        NSString *code = gFailureCode;
        report(@"USB interface:", failureText());
        if ([code isEqualToString:@"needs_prepare"]) {
            printf("\nmacOS still holds the scanner with its storage driver. Run this first (asks for your password):\n"
                   "  sudo \"%s\" prepare --any\nthen run probe again. Unplugging the scanner undoes it.\n",
                   NSProcessInfo.processInfo.arguments.firstObject.UTF8String);
        }
        return 1;
    }
    const IOUSBInterfaceDescriptor *iface = gInterface.interfaceDescriptor;
    report(@"USB interface:", [NSString stringWithFormat:@"class %02x/%02x/%02x, %d endpoints, opened",
                               iface->bInterfaceClass, iface->bInterfaceSubClass, iface->bInterfaceProtocol, iface->bNumEndpoints]);
    gDeadline = now() + 60;
    int result = 1;
    do {
        // 1. INQUIRY standard, tel que macOS l'envoie à n'importe quelle clé USB.
        uint8_t inquiryCDB[6] = { 0x12, 0, 0, 0, 36, 0 }, standard[36];
        if (!transact(inquiryCDB, sizeof inquiryCDB, standard, sizeof standard, NULL, 0)) {
            report(@"1 Standard INQUIRY:", failureText());
            break;
        }
        report(@"1 Standard INQUIRY:", [NSString stringWithFormat:@"%@  \"%@\"", hex(standard, sizeof standard),
                                        printable(standard + 8, 28)]);

        // 2. Signature du pont Novatek. Sans elle, ce moteur ne sait pas parler au scanner.
        uint8_t magic[4];
        if (!bridge(0xff, 2, 0, magic, sizeof magic, NULL, 0)) {
            report(@"2 Bridge signature:", failureText());
            break;
        }
        report(@"2 Bridge signature:", [NSString stringWithFormat:@"%@  \"%@\"", hex(magic, 4), printable(magic, 4)]);
        if (memcmp(magic, "NOVA", 4)) { report(@"", @"not the NOVA bridge: stopping here"); break; }
        result = 0;

        // 3. Identité USB vue par le pont (canaux 3 et 4).
        uint8_t vendor[2], product[2];
        if (!readChannel(3, vendor, 2) || !readChannel(4, product, 2)) { report(@"3 Bridge USB identity:", failureText()); break; }
        report(@"3 Bridge USB identity:", [NSString stringWithFormat:@"%@ / %@", hex(vendor, 2), hex(product, 2)]);

        // 4. Identité et capacités du scanner (commande 12 par le pont).
        uint8_t command[10] = { 0x12, 0, 0, 0, 5 }, inquiry[255];
        uint32_t status = 0;
        if (!scannerCommand(command, inquiry, 5, NULL, 0, &status)) { report(@"4 Scanner INQUIRY:", failureText()); break; }
        unsigned length = (unsigned)inquiry[4] + 5;
        if (length > 255) length = 255;
        if (status || length < 36) {
            report(@"4 Scanner INQUIRY:", [NSString stringWithFormat:@"status 0x%08x, header %@", status, hex(inquiry, 5)]);
            break;
        }
        command[4] = (uint8_t)length;
        if (!scannerCommand(command, inquiry, length, NULL, 0, &status)) { report(@"4 Scanner INQUIRY:", failureText()); break; }
        report(@"4 Scanner INQUIRY:", [NSString stringWithFormat:@"status 0x%08x, %u bytes, \"%@\"", status, length,
                                       printable(inquiry + 8, 28)]);
        report(@"", hex(inquiry, length));

        // 5 à 9 : questions sans effet. Un refus est noté, sans arrêter le diagnostic.
        uint8_t ready[10] = { 0x00 };
        report(@"5 Test unit ready:", scannerCommand(ready, NULL, 0, NULL, 0, &status)
               ? [NSString stringWithFormat:@"status 0x%08x", status] : failureText());
        if (gPoisoned) break;

        uint8_t lightQuery[10] = { 0x28, 0, 0xa0, 0, 0x0a, 0x0d, 0, 0, 2 }, light[2];
        report(@"6 Light state:", scannerCommand(lightQuery, light, sizeof light, NULL, 0, &status)
               ? [NSString stringWithFormat:@"status 0x%08x, %@", status, hex(light, sizeof light)] : failureText());
        if (gPoisoned) break;

        uint8_t formatQuery[10] = { 0x28, 0, 0x60, 0, 0x0a, 0x0d, 0, 0, 32 }, calibration[32];
        report(@"7 Calibration format:", scannerCommand(formatQuery, calibration, sizeof calibration, NULL, 0, &status)
               ? [NSString stringWithFormat:@"status 0x%08x, %@", status, hex(calibration, sizeof calibration)] : failureText());
        if (gPoisoned) break;

        uint8_t mediaQuery[10] = { 0x08, 0, 0, 0, 1 }, media[1];
        report(@"8 Media check:", scannerCommand(mediaQuery, media, sizeof media, NULL, 0, &status)
               ? [NSString stringWithFormat:@"status 0x%08x, %@", status, hex(media, 1)] : failureText());
        if (gPoisoned) break;

        uint8_t senseQuery[10] = { 0x03, 0, 0, 0, 22 }, sense[22];
        report(@"9 Request sense:", scannerCommand(senseQuery, sense, sizeof sense, NULL, 0, &status)
               ? [NSString stringWithFormat:@"status 0x%08x, %@", status, hex(sense, sizeof sense)] : failureText());
    } while (0);
    gDeadline = 0;
    closeUSB();
    printf("\nDone. Please paste everything above into a GitHub issue, with the scanner model and macOS version.\n");
    return result;
}

// Arrêt demandé (bouton « Terminer » ou Ctrl+C) : on termine la feuille en
// cours, puis on s'arrête. Couper le moteur en pleine feuille la laisserait
// coincée dans le scanner.
static void installStopHandler(void) {
    signal(SIGTERM, SIG_IGN);
    signal(SIGINT, SIG_IGN);
    static dispatch_source_t sources[2];
    int signals[2] = { SIGTERM, SIGINT };
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    for (int i = 0; i < 2; i++) {
        sources[i] = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, signals[i], 0, queue);
        dispatch_source_set_event_handler(sources[i], ^{ gCancel = 1; });
        dispatch_resume(sources[i]);
    }
}

static int usage(void) {
    emitError(@"usage", @"Usage : novascan prepare | status [--media] | scan --mode color|gray|bw --dpi 150|200|300 [--duplex] [--sheets N] [--raw] --out DOSSIER");
    return 64;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);
        if (argc < 2) return usage();
        NSString *command = @(argv[1]);
        if ([command isEqualToString:@"probe"]) return argc == 2 ? runProbe() : usage();
        if ([command isEqualToString:@"prepare"] && argc == 3 && !strcmp(argv[2], "--any")) {
            // Diagnostic : tout scanner Brother DSmobile, pas seulement le DS-720D.
            int found = selectAnyDSMobile();
            if (found != 1) {
                emitError(found ? @"several" : @"offline",
                          found ? @"Plusieurs scanners Brother sont branchés ; n'en laisser qu'un."
                                : @"Aucun scanner Brother DS-/MDS- branché.");
                return 1;
            }
            return runPrepare();
        }
        NSString *mode = @"color", *outDir = nil, *rawPath = nil;
        int dpi = kNativeDPI, sheets = 0, waitSeconds = 60;
        BOOL duplex = NO, media = NO, keepRaw = NO;
        int first = 2;
        if ([command isEqualToString:@"decode"]) {
            if (argc < 3) return usage();
            rawPath = @(argv[2]);
            first = 3;
        }
        for (int i = first; i < argc; i++) {
            NSString *arg = @(argv[i]);
            if ([arg isEqualToString:@"--verbose"]) gVerbose = YES;
            else if ([arg isEqualToString:@"--duplex"]) duplex = YES;
            else if ([arg isEqualToString:@"--media"]) media = YES;
            else if ([arg isEqualToString:@"--raw"]) keepRaw = YES;
            else if ([arg isEqualToString:@"--plain"]) gPlain = YES;
            else if ([arg isEqualToString:@"--mode"] && i + 1 < argc) mode = @(argv[++i]);
            else if ([arg isEqualToString:@"--dpi"] && i + 1 < argc) dpi = atoi(argv[++i]);
            else if ([arg isEqualToString:@"--sheets"] && i + 1 < argc) sheets = atoi(argv[++i]);
            else if ([arg isEqualToString:@"--wait"] && i + 1 < argc) waitSeconds = atoi(argv[++i]);
            else if ([arg isEqualToString:@"--out"] && i + 1 < argc) outDir = @(argv[++i]);
            else return usage();
        }
        if ([command isEqualToString:@"prepare"]) return argc == 2 ? runPrepare() : usage();
        if ([command isEqualToString:@"install-service"]) return argc == 2 ? runInstallService() : usage();
        if ([command isEqualToString:@"uninstall-service"]) return argc == 2 ? runUninstallService() : usage();
        if ([command isEqualToString:@"status"]) return runStatus(media);
        BOOL isDecode = [command isEqualToString:@"decode"];
        if ([command isEqualToString:@"scan"] || isDecode) {
            if (!outDir || ![@[@"color", @"gray", @"bw"] containsObject:mode] ||
                (dpi != 150 && dpi != 200 && dpi != 300)) return usage();
            if (isDecode) return runDecode(rawPath, mode, dpi, duplex, outDir);
            installStopHandler();
            return runScan(mode, dpi, duplex, sheets, waitSeconds, keepRaw, outDir);
        }
        return usage();
    }
}
