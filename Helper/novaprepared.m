// novaprepared — service d'autorisation du moteur natif DS-720D.
//
// Facultatif. Installé seulement si l'utilisateur le demande dans l'app
// (« Ne plus demander… »), il évite de retaper le mot de passe administrateur
// à chaque branchement du scanner.
//
// Ce service tourne en root, lancé à la demande par launchd. Il est donc
// volontairement minuscule et ne sait faire QU'UNE chose : demander à macOS de
// reconfigurer le Brother DS-720D (USB 04f9:60e2) sans lui rattacher le pilote
// de stockage, puis rendre la main.
//
//   - Il ne lit AUCUN paramètre venant de l'appelant : ni chemin, ni commande,
//     ni identifiant d'appareil. Tout message reçu déclenche la même action.
//   - Il n'ouvre pas l'interface du scanner, ne lui envoie aucune commande, ne
//     lit ni n'écrit aucun fichier.
//   - Si le scanner est déjà libre, il ne fait rien : un scan en cours n'est
//     donc jamais interrompu.
//   - Il s'arrête de lui-même après 20 secondes d'inactivité.
//
// Limite connue : sans signature Apple « Developer ID », le service ne peut pas
// vérifier qui l'appelle. N'importe quel programme du Mac peut donc lui demander
// de libérer le scanner. Conséquence au pire : le pilote Brother perd le scanner
// jusqu'à son rebranchement.
//
// Installé sous : /Library/PrivilegedHelperTools/io.github.10yar.BrotherPortableScanner.usbprepare
// Déclaré par   : /Library/LaunchDaemons/io.github.10yar.BrotherPortableScanner.usbprepare.plist

#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOUSBHost/IOUSBHost.h>
#import <xpc/xpc.h>
#include <unistd.h>

#define SERVICE_NAME "io.github.10yar.BrotherPortableScanner.usbprepare"

enum { kVendorID = 0x04f9, kProductID = 0x60e2, kIdleSeconds = 20 };

// Renvoie le service unique correspondant, ou 0. *count reçoit le nombre trouvé.
static io_service_t copyService(const char *className, NSDictionary *properties, int *count) {
    CFMutableDictionaryRef match = IOServiceMatching(className);
    CFDictionarySetValue(match, CFSTR("IOPropertyMatch"), (__bridge CFDictionaryRef)properties);
    io_iterator_t iterator = IO_OBJECT_NULL;
    *count = 0;
    if (IOServiceGetMatchingServices(MACH_PORT_NULL, match, &iterator) != KERN_SUCCESS) return IO_OBJECT_NULL;
    io_service_t first = IO_OBJECT_NULL, next;
    while ((next = IOIteratorNext(iterator))) {
        if ((*count)++ == 0) first = next; else IOObjectRelease(next);
    }
    IOObjectRelease(iterator);
    if (*count != 1 && first) { IOObjectRelease(first); first = IO_OBJECT_NULL; }
    return first;
}

// Vrai si le pilote de stockage de macOS est rattaché à l'interface du scanner.
static BOOL storageDriverAttached(void) {
    int count = 0;
    io_service_t interface = copyService("IOUSBHostInterface",
                                         @{ @"idVendor": @(kVendorID), @"idProduct": @(kProductID),
                                            @"bInterfaceNumber": @0, @"bInterfaceClass": @8 }, &count);
    if (!interface) return NO;
    BOOL attached = NO;
    io_iterator_t children = IO_OBJECT_NULL;
    if (IORegistryEntryGetChildIterator(interface, kIOServicePlane, &children) == KERN_SUCCESS) {
        io_object_t child;
        while ((child = IOIteratorNext(children))) {
            io_name_t className = {0};
            if (IOObjectGetClass(child, className) == KERN_SUCCESS && strstr(className, "MassStorage")) attached = YES;
            IOObjectRelease(child);
        }
        IOObjectRelease(children);
    }
    IOObjectRelease(interface);
    return attached;
}

// L'unique action du service. Renvoie NULL en cas de succès, sinon un code d'erreur.
static const char *prepareScanner(void) {
    int count = 0;
    io_service_t service = copyService("IOUSBHostDevice",
                                       @{ @"idVendor": @(kVendorID), @"idProduct": @(kProductID) }, &count);
    if (!service) return count ? "several" : "offline";
    if (!storageDriverAttached()) {          // déjà libre : ne rien toucher
        IOObjectRelease(service);
        return NULL;
    }
    NSError *error = nil;
    IOUSBHostDevice *device = [[IOUSBHostDevice alloc] initWithIOService:service
                                                                 options:IOUSBHostObjectInitOptionsDeviceCapture
                                                                   queue:nil
                                                                   error:&error
                                                         interestHandler:nil];
    IOObjectRelease(service);
    if (!device) return "capture";
    BOOL ok = NO;
    const IOUSBConfigurationDescriptor *config = [device configurationDescriptorWithIndex:0 error:&error];
    if (config) ok = [device configureWithValue:config->bConfigurationValue matchInterfaces:NO error:&error];
    [device destroyWithOptions:IOUSBHostObjectDestroyOptionsDeviceSurrender];
    return ok ? NULL : "capture";
}

int main(void) {
    @autoreleasepool {
        if (geteuid() != 0) return 77;
        dispatch_queue_t queue = dispatch_queue_create(SERVICE_NAME, DISPATCH_QUEUE_SERIAL);

        // Arrêt automatique après une période sans demande.
        dispatch_source_t idle = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
        void (^touch)(void) = ^{
            dispatch_source_set_timer(idle, dispatch_time(DISPATCH_TIME_NOW, kIdleSeconds * NSEC_PER_SEC),
                                      DISPATCH_TIME_FOREVER, NSEC_PER_SEC);
        };
        dispatch_source_set_event_handler(idle, ^{ exit(0); });
        touch();
        dispatch_resume(idle);

        xpc_connection_t listener = xpc_connection_create_mach_service(SERVICE_NAME, queue,
                                                                       XPC_CONNECTION_MACH_SERVICE_LISTENER);
        if (!listener) return 78;
        xpc_connection_set_event_handler(listener, ^(xpc_object_t peer) {
            if (xpc_get_type(peer) != XPC_TYPE_CONNECTION) return;
            xpc_connection_set_target_queue((xpc_connection_t)peer, queue);
            xpc_connection_set_event_handler((xpc_connection_t)peer, ^(xpc_object_t message) {
                if (xpc_get_type(message) != XPC_TYPE_DICTIONARY) return;
                touch();
                // Le contenu du message est ignoré : aucune donnée de l'appelant n'est utilisée.
                xpc_object_t reply = xpc_dictionary_create_reply(message);
                if (!reply) return;
                @autoreleasepool {
                    const char *problem = prepareScanner();
                    xpc_dictionary_set_bool(reply, "ok", problem == NULL);
                    if (problem) xpc_dictionary_set_string(reply, "error", problem);
                }
                xpc_connection_send_message(xpc_dictionary_get_remote_connection(message), reply);
                touch();
            });
            xpc_connection_resume((xpc_connection_t)peer);
        });
        xpc_connection_resume(listener);
        dispatch_main();
    }
}
