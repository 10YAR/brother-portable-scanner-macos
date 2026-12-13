// twainscan — moteur de scan : pilote un scanner à travers son pilote TWAIN.
//
// Conçu et testé avec le Brother DS-720D (pilote TWAIN officiel, Intel uniquement).
// Il fonctionne en principe avec tout scanner dont le pilote TWAIN est installé
// (/Library/Image Capture/TWAIN Data Sources), mais seuls les comportements du
// DS-720D ont été vérifiés sur du vrai matériel.
//
// Binaire universel : l'app le lance en natif quand le pilote existe pour ce
// processeur, sinon en x86_64 sous Rosetta (cas du DS-720D).
//
// Usage :
//   twainscan list
//   twainscan status [--source NOM]
//   twainscan scan [--source NOM] --mode color|gray|bw --dpi N [--duplex] [--wait S] --out DOSSIER
//     --source NOM : nom exact du pilote TWAIN (donné par « list ») ; sans cette
//                    option, le premier pilote installé est utilisé.
//     --wait S     : attend jusqu'à S secondes qu'une feuille soit insérée.
//
// Un « scan » est une session : avec un chargeur, le pilote enchaîne les feuilles
// tant qu'on lui en présente (le DS-720D ignore CAP_XFERCOUNT) et s'arrête de
// lui-même quand il n'y en a plus (~30 s d'attente sur le DS-720D). Pour terminer
// plus tôt, envoyer SIGTERM : les pages déjà reçues sont conservées et l'outil se
// termine avec l'événement « done ».
//
// Chaque événement est écrit sur stdout sous la forme d'une ligne « @@SCAN {json} ».
// (Les pilotes écrivent parfois leurs propres messages sur stdout, d'où le préfixe.)

#import <Cocoa/Cocoa.h>
#import <CoreServices/CoreServices.h>
#import <ImageIO/ImageIO.h>
#import <TWAIN/TWAIN.h>
#import <objc/runtime.h>

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static TW_IDENTITY gApp;
static TW_IDENTITY gSrc;
static BOOL gDSMOpen = NO, gDSOpen = NO, gDSEnabled = NO;
static volatile sig_atomic_t gXferReady = 0, gCloseRequested = 0, gCancel = 0;
static BOOL gVerbose = NO;
static NSString *gSourceName = nil;   // pilote demandé avec --source, ou nil
static volatile int gPagesDone = 0;          // pages déjà écrites et annoncées

// MARK: - Parade à un bug du pilote Brother DS-720D
//
// Le pilote manipule sa fenêtre de progression depuis un thread secondaire
// (-[DS720DDS nextJob] -> closeTransportWindow -> -[NSWindow close]).
// Les macOS récents interrompent le processus dans ce cas (SIGILL).
// On redirige donc vers le thread principal les appels de fenêtre faits ailleurs.
// Cela ne concerne que ce processus ; le pilote sur disque n'est pas modifié.

@interface NSWindow (DSMainThreadShim)
@end

@implementation NSWindow (DSMainThreadShim)

- (void)ds_close {
    if ([NSThread isMainThread]) { [self ds_close]; return; }
    dispatch_async(dispatch_get_main_queue(), ^{ [self ds_close]; });
}
- (void)ds_orderOut:(id)sender {
    if ([NSThread isMainThread]) { [self ds_orderOut:sender]; return; }
    dispatch_async(dispatch_get_main_queue(), ^{ [self ds_orderOut:sender]; });
}
- (void)ds_orderFront:(id)sender {
    if ([NSThread isMainThread]) { [self ds_orderFront:sender]; return; }
    dispatch_async(dispatch_get_main_queue(), ^{ [self ds_orderFront:sender]; });
}
- (void)ds_makeKeyAndOrderFront:(id)sender {
    if ([NSThread isMainThread]) { [self ds_makeKeyAndOrderFront:sender]; return; }
    dispatch_async(dispatch_get_main_queue(), ^{ [self ds_makeKeyAndOrderFront:sender]; });
}
- (void)ds_orderFrontRegardless {
    if ([NSThread isMainThread]) { [self ds_orderFrontRegardless]; return; }
    dispatch_async(dispatch_get_main_queue(), ^{ [self ds_orderFrontRegardless]; });
}
- (void)ds_performClose:(id)sender {
    if ([NSThread isMainThread]) { [self ds_performClose:sender]; return; }
    dispatch_async(dispatch_get_main_queue(), ^{ [self ds_performClose:sender]; });
}

@end

static void installWindowShim(void) {
    Class c = [NSWindow class];
    SEL pairs[][2] = {
        { @selector(close), @selector(ds_close) },
        { @selector(orderOut:), @selector(ds_orderOut:) },
        { @selector(orderFront:), @selector(ds_orderFront:) },
        { @selector(makeKeyAndOrderFront:), @selector(ds_makeKeyAndOrderFront:) },
        { @selector(orderFrontRegardless), @selector(ds_orderFrontRegardless) },
        { @selector(performClose:), @selector(ds_performClose:) },
    };
    for (size_t i = 0; i < sizeof pairs / sizeof pairs[0]; i++) {
        Method a = class_getInstanceMethod(c, pairs[i][0]);
        Method b = class_getInstanceMethod(c, pairs[i][1]);
        if (a && b) method_exchangeImplementations(a, b);
    }
}

// MARK: - Sortie

static void emit(NSDictionary *event) {
    if (gVerbose) {
        NSMutableDictionary *m = [event mutableCopy];
        m[@"t"] = @(round(CFAbsoluteTimeGetCurrent() * 10) / 10 - 8e8);
        event = m;
    }
    NSData *json = [NSJSONSerialization dataWithJSONObject:event options:0 error:NULL];
    if (!json) return;
    fprintf(stdout, "@@SCAN %.*s\n", (int)json.length, (const char *)json.bytes);
    fflush(stdout);
}

static void emitError(NSString *code, NSString *message, TW_UINT16 rc, TW_UINT16 cc) {
    emit(@{ @"event": @"error", @"code": code, @"message": message, @"rc": @(rc), @"cc": @(cc) });
}

// MARK: - Aides TWAIN

// Sur Mac, les chaînes TWAIN sont des chaînes Pascal (octet de longueur en tête).
static NSString *twString(const unsigned char *s, size_t cap) {
    size_t clen = strnlen((const char *)s, cap);
    if (s[0] > 0 && s[0] < cap && clen == (size_t)s[0] + 1) {
        return [[NSString alloc] initWithBytes:s + 1 length:s[0] encoding:NSMacOSRomanStringEncoding] ?: @"";
    }
    return [[NSString alloc] initWithBytes:s length:clen encoding:NSMacOSRomanStringEncoding] ?: @"";
}

static void setPascalString(unsigned char *dst, size_t cap, const char *src) {
    size_t n = strlen(src);
    if (n > cap - 2) n = cap - 2;
    dst[0] = (unsigned char)n;
    memcpy(dst + 1, src, n);
    dst[n + 1] = 0;
}

static TW_UINT16 conditionCode(pTW_IDENTITY dest) {
    TW_STATUS st = {0};
    DSM_Entry(&gApp, dest, DG_CONTROL, DAT_STATUS, MSG_GET, (TW_MEMREF)&st);
    return st.ConditionCode;
}

static NSString *conditionMessage(TW_UINT16 cc) {
    switch (cc) {
        case TWCC_PAPERJAM:          return @"Bourrage papier. Ouvrez le scanner, retirez la feuille et réessayez.";
        case TWCC_PAPERDOUBLEFEED:   return @"Plusieurs feuilles ont été entraînées en même temps.";
        case TWCC_CHECKDEVICEONLINE: return @"Le scanner ne répond plus. Vérifiez le câble USB.";
        case TWCC_LOWMEMORY:         return @"Mémoire insuffisante pour ce scan. Essayez une résolution plus basse.";
        case TWCC_MAXCONNECTIONS:    return @"Le scanner est déjà utilisé par une autre application.";
        case TWCC_NODS:              return @"Pilote TWAIN du scanner introuvable.";
        case TWCC_SEQERROR:          return @"Le pilote a refusé la commande (séquence invalide).";
        case TWCC_BADVALUE:          return @"Le pilote a refusé un réglage (valeur hors limites).";
        case TWCC_OPERATIONERROR:    return @"Le pilote du scanner a signalé une erreur.";
        default:                     return [NSString stringWithFormat:@"Erreur du pilote du scanner (code %u).", cc];
    }
}

static BOOL getOneValue(TW_UINT16 cap, TW_UINT32 *out) {
    TW_CAPABILITY c = { cap, TWON_DONTCARE16, NULL };
    TW_UINT16 rc = DSM_Entry(&gApp, &gSrc, DG_CONTROL, DAT_CAPABILITY, MSG_GETCURRENT, (TW_MEMREF)&c);
    if (rc != TWRC_SUCCESS || c.hContainer == NULL) return NO;
    Handle h = (Handle)c.hContainer;
    BOOL ok = NO;
    HLock(h);
    if (c.ConType == TWON_ONEVALUE) {
        const TW_ONEVALUE *v = (const TW_ONEVALUE *)*h;
        switch (v->ItemType) {
            case TWTY_BOOL: case TWTY_UINT16: case TWTY_INT16:
                *out = (TW_UINT16)v->Item; ok = YES; break;
            case TWTY_UINT8: case TWTY_INT8:
                *out = (TW_UINT8)v->Item; ok = YES; break;
            default:
                *out = v->Item; ok = YES; break;
        }
    }
    HUnlock(h);
    DisposeHandle(h);
    return ok;
}

static TW_UINT16 setOneValue(TW_UINT16 cap, TW_UINT16 type, TW_UINT32 raw) {
    Handle h = NewHandleClear(sizeof(TW_ONEVALUE));
    if (!h) return TWRC_FAILURE;
    TW_ONEVALUE *v = (TW_ONEVALUE *)*h;
    v->ItemType = type;
    v->Item = raw;
    TW_CAPABILITY c = { cap, TWON_ONEVALUE, (TW_HANDLE)h };
    TW_UINT16 rc = DSM_Entry(&gApp, &gSrc, DG_CONTROL, DAT_CAPABILITY, MSG_SET, (TW_MEMREF)&c);
    DisposeHandle(h);
    return rc;
}

static TW_UINT16 setFix32(TW_UINT16 cap, double value) {
    TW_FIX32 f;
    TW_INT32 scaled = (TW_INT32)(value * 65536.0 + 0.5);
    f.Whole = (TW_INT16)(scaled >> 16);
    f.Frac = (TW_UINT16)(scaled & 0xFFFF);
    TW_UINT32 raw = 0;
    memcpy(&raw, &f, sizeof f);
    return setOneValue(cap, TWTY_FIX32, raw);
}

static double fix32ToDouble(TW_FIX32 f) { return f.Whole + f.Frac / 65536.0; }

static void pumpEvents(NSTimeInterval seconds) {
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:seconds];
    for (;;) {
        NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until
                                           inMode:NSDefaultRunLoopMode dequeue:YES];
        if (!e) break;
        [NSApp sendEvent:e];
    }
}

static TW_UINT16 twainCallback(pTW_IDENTITY origin, pTW_IDENTITY dest, TW_UINT32 dg,
                               TW_UINT16 dat, TW_UINT16 msg, TW_MEMREF data) {
    if (msg == MSG_XFERREADY) gXferReady = 1;
    else if (msg == MSG_CLOSEDSREQ || msg == MSG_CLOSEDSOK) gCloseRequested = 1;
    return TWRC_SUCCESS;
}

// Arrêt demandé (bouton « Terminer » de l'app, ou Ctrl+C).
// Le thread principal peut être bloqué dans le pilote, qui attend la feuille
// suivante : on lui laisse 1,5 s pour sortir proprement, sinon on termine ici.
static void installStopHandler(void) {
    signal(SIGTERM, SIG_IGN);
    signal(SIGINT, SIG_IGN);
    static dispatch_source_t sources[2];
    int sigs[2] = { SIGTERM, SIGINT };
    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    for (int i = 0; i < 2; i++) {
        sources[i] = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, sigs[i], 0, q);
        dispatch_source_set_event_handler(sources[i], ^{
            gCancel = 1;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), q, ^{
                if (gPagesDone > 0) {
                    emit(@{ @"event": @"done", @"pages": @(gPagesDone), @"stopped": @YES });
                    _exit(0);
                }
                emitError(@"cancelled", @"Scan annulé.", 0, 0);
                _exit(1);
            });
        });
        dispatch_resume(sources[i]);
    }
}

// MARK: - Ouverture / fermeture

static void closeEverything(void) {
    if (gDSEnabled) {
        TW_PENDINGXFERS p = {0};
        DSM_Entry(&gApp, &gSrc, DG_CONTROL, DAT_PENDINGXFERS, MSG_RESET, (TW_MEMREF)&p);
        TW_USERINTERFACE ui = { FALSE, FALSE, NULL };
        DSM_Entry(&gApp, &gSrc, DG_CONTROL, DAT_USERINTERFACE, MSG_DISABLEDS, (TW_MEMREF)&ui);
        gDSEnabled = NO;
    }
    if (gDSOpen) {
        DSM_Entry(&gApp, NULL, DG_CONTROL, DAT_IDENTITY, MSG_CLOSEDS, (TW_MEMREF)&gSrc);
        gDSOpen = NO;
    }
    if (gDSMOpen) {
        DSM_Entry(&gApp, NULL, DG_CONTROL, DAT_PARENT, MSG_CLOSEDSM, NULL);
        gDSMOpen = NO;
    }
}

static BOOL dsMobileCaptureRunning(void) {
    return [NSRunningApplication runningApplicationsWithBundleIdentifier:@"Avision.DSmobileCapture"].count > 0;
}

static BOOL openDSM(void) {
    memset(&gApp, 0, sizeof gApp);
    gApp.Version.MajorNum = 1;
    gApp.Version.Language = TWLG_FRN;
    gApp.Version.Country = TWCY_FRANCE;
    setPascalString(gApp.Version.Info, sizeof gApp.Version.Info, "1.0");
    gApp.ProtocolMajor = TWON_PROTOCOLMAJOR;
    gApp.ProtocolMinor = TWON_PROTOCOLMINOR;
    gApp.SupportedGroups = DG_IMAGE | DG_CONTROL;
    setPascalString(gApp.Manufacturer, sizeof gApp.Manufacturer, "ScannerApp");
    setPascalString(gApp.ProductFamily, sizeof gApp.ProductFamily, "ScannerApp");
    setPascalString(gApp.ProductName, sizeof gApp.ProductName, "ScannerApp");

    TW_UINT16 rc = DSM_Entry(&gApp, NULL, DG_CONTROL, DAT_PARENT, MSG_OPENDSM, NULL);
    if (rc != TWRC_SUCCESS) {
        emitError(@"dsm", @"Impossible d'initialiser TWAIN sur ce Mac.", rc, conditionCode(NULL));
        return NO;
    }
    gDSMOpen = YES;
    return YES;
}

// Pilotes TWAIN installés et chargeables par ce processus (32 au plus).
static int listSources(TW_IDENTITY *out, int capacity) {
    int count = 0;
    TW_IDENTITY cur;
    memset(&cur, 0, sizeof cur);
    TW_UINT16 rc = DSM_Entry(&gApp, NULL, DG_CONTROL, DAT_IDENTITY, MSG_GETFIRST, (TW_MEMREF)&cur);
    while (rc == TWRC_SUCCESS && count < capacity) {
        out[count++] = cur;
        memset(&cur, 0, sizeof cur);
        rc = DSM_Entry(&gApp, NULL, DG_CONTROL, DAT_IDENTITY, MSG_GETNEXT, (TW_MEMREF)&cur);
    }
    return count;
}

static NSString *sourceName(const TW_IDENTITY *identity) {
    return twString(identity->ProductName, sizeof identity->ProductName);
}

static BOOL openSource(void) {
    if (!openDSM()) return NO;

    TW_IDENTITY sources[32];
    int count = listSources(sources, 32);
    if (count == 0) {
        emitError(@"no_driver",
                  @"Aucun pilote de scanner TWAIN n'est installé. Installez le pilote du fabricant (pour un Brother DSmobile : il est livré avec DSmobileCapture).", 0, 0);
        return NO;
    }
    int chosen = -1;
    if (gSourceName.length) {
        for (int i = 0; i < count; i++) {
            if ([sourceName(&sources[i]) isEqualToString:gSourceName]) { chosen = i; break; }
        }
        if (chosen < 0) {
            emitError(@"no_source", @"Le pilote de ce scanner n'est plus installé.", 0, 0);
            return NO;
        }
    } else {
        chosen = 0;
    }
    gSrc = sources[chosen];

    // DSmobileCapture (app Brother des DS-620/720D/820W/920DW) garde le scanner pour
    // lui : tant qu'il est ouvert, l'ouverture du pilote ne rend jamais la main.
    if ([sourceName(&gSrc) rangeOfString:@"DS-"].location != NSNotFound && dsMobileCaptureRunning()) {
        emitError(@"busy",
                  @"DSmobileCapture est ouvert et occupe le scanner. Quittez-le (Cmd+Q) puis réessayez.", 0, 0);
        return NO;
    }

    emit(@{ @"event": @"opening", @"name": sourceName(&gSrc) });
    TW_UINT16 rc = DSM_Entry(&gApp, NULL, DG_CONTROL, DAT_IDENTITY, MSG_OPENDS, (TW_MEMREF)&gSrc);
    if (rc != TWRC_SUCCESS) {
        TW_UINT16 cc = conditionCode(NULL);
        emitError(@"open", @"Scanner introuvable. Vérifiez qu'il est branché et allumé.", rc, cc);
        return NO;
    }
    gDSOpen = YES;

    TW_UINT32 online = 1;
    if (getOneValue(CAP_DEVICEONLINE, &online) && !online) {
        emitError(@"offline", @"Scanner introuvable. Vérifiez qu'il est branché et allumé.", 0, 0);
        return NO;
    }
    return YES;
}

// MARK: - Écriture PNG

static BOOL writePNG(NSData *pixels, size_t width, size_t height, size_t bytesPerRow,
                     int bitsPerPixel, double dpi, NSString *path) {
    size_t bitsPerComponent = (bitsPerPixel == 1) ? 1 : 8;
    CGColorSpaceRef space = (bitsPerPixel == 24) ? CGColorSpaceCreateDeviceRGB() : CGColorSpaceCreateDeviceGray();
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)pixels);
    CGImageRef image = CGImageCreate(width, height, bitsPerComponent, bitsPerPixel, bytesPerRow, space,
                                     (CGBitmapInfo)kCGImageAlphaNone, provider, NULL, false,
                                     kCGRenderingIntentDefault);
    BOOL ok = NO;
    if (image) {
        NSURL *url = [NSURL fileURLWithPath:path];
        CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, CFSTR("public.png"), 1, NULL);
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

// MARK: - Attente d'une image
//
// Ce pilote n'accepte pas l'enregistrement d'un callback. On l'interroge donc :
// d'abord à la façon TWAIN Mac classique (DAT_EVENT), puis en demandant les
// informations d'image, qui ne sont disponibles qu'une fois l'image prête.
// Retour : 1 = image prête (info remplie), 0 = délai dépassé, -1 = annulé/fermé.
static int waitForImage(NSTimeInterval timeout, TW_IMAGEINFO *info, const char **how) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    NSDate *nextInfoTry = [NSDate date];
    unsigned char blankEvent[64];
    for (;;) {
        if (gCancel || (gCloseRequested && !gXferReady)) return -1;

        if ([nextInfoTry timeIntervalSinceNow] <= 0 || gXferReady) {
            memset(info, 0, sizeof *info);
            TW_UINT16 rc = DSM_Entry(&gApp, &gSrc, DG_IMAGE, DAT_IMAGEINFO, MSG_GET, (TW_MEMREF)info);
            if (rc == TWRC_SUCCESS) { *how = gXferReady ? "signal" : "imageinfo"; return 1; }
            nextInfoTry = [NSDate dateWithTimeIntervalSinceNow:0.25];
        }

        memset(blankEvent, 0, sizeof blankEvent);
        TW_EVENT ev = { (TW_MEMREF)blankEvent, MSG_NULL };
        DSM_Entry(&gApp, &gSrc, DG_CONTROL, DAT_EVENT, MSG_PROCESSEVENT, (TW_MEMREF)&ev);
        if (ev.TWMessage == MSG_XFERREADY) gXferReady = 1;
        else if (ev.TWMessage == MSG_CLOSEDSREQ) gCloseRequested = 1;

        if ([deadline timeIntervalSinceNow] <= 0) return 0;
        pumpEvents(0.05);
    }
}

// MARK: - Commandes

static int runList(void) {
    if (!openDSM()) { closeEverything(); return 1; }
    TW_IDENTITY sources[32];
    int count = listSources(sources, 32);
    NSMutableArray *items = [NSMutableArray array];
    for (int i = 0; i < count; i++) {
        [items addObject:@{ @"name": sourceName(&sources[i]),
                            @"manufacturer": twString(sources[i].Manufacturer, sizeof sources[i].Manufacturer) }];
    }
    emit(@{ @"event": @"sources", @"sources": items });
    closeEverything();
    return 0;
}

static int runStatus(void) {
    if (!openSource()) { closeEverything(); return 1; }
    TW_UINT32 loaded = 0, duplex = 0;
    BOOL knowsLoaded = getOneValue(CAP_FEEDERLOADED, &loaded);
    getOneValue(CAP_DUPLEX, &duplex);
    emit(@{ @"event": @"status",
            @"name": sourceName(&gSrc),
            @"paperLoaded": knowsLoaded ? (loaded ? @YES : @NO) : [NSNull null],
            @"duplex": duplex ? @YES : @NO });
    closeEverything();
    return 0;
}

static int runScan(NSString *mode, int dpi, BOOL duplex, int waitSeconds, NSString *outDir) {
    if (!openSource()) { closeEverything(); return 1; }

    // Attente de la première feuille, pour les scanners qui savent dire s'ils en
    // tiennent une (scanners à défilement comme le DS-720D, chargeurs automatiques).
    // Ceux qui ne le savent pas (scanner à plat) passent directement au scan.
    //
    // Limite connue : un multifonction « chargeur + vitre » dont le chargeur est vide
    // attendra une feuille au lieu de numériser la vitre. Une détection automatique
    // a été essayée (désactiver le chargeur et relire le réglage) puis retirée : le
    // pilote du DS-720D accepte ce réglage alors qu'il n'a pas de vitre.
    TW_UINT32 loaded = 1;
    if (getOneValue(CAP_FEEDERLOADED, &loaded) && !loaded) {
        if (waitSeconds > 0) {
            emit(@{ @"event": @"waiting_paper" });
            NSDate *until = [NSDate dateWithTimeIntervalSinceNow:waitSeconds];
            while (!loaded && !gCancel && [until timeIntervalSinceNow] > 0) {
                pumpEvents(0.4);
                if (!getOneValue(CAP_FEEDERLOADED, &loaded)) break;
            }
        }
        if (gCancel) {
            emitError(@"cancelled", @"Scan annulé.", 0, 0);
            closeEverything();
            return 1;
        }
        if (!loaded) {
            emitError(@"no_paper", @"Aucune feuille détectée. Insérez une page dans le scanner puis relancez.", 0, 0);
            closeEverything();
            return 1;
        }
    }

    TW_UINT16 pixelType = TWPT_RGB;
    if ([mode isEqualToString:@"gray"]) pixelType = TWPT_GRAY;
    else if ([mode isEqualToString:@"bw"]) pixelType = TWPT_BW;

    struct { const char *name; TW_UINT16 rc; BOOL required; } steps[8];
    int n = 0;
    steps[n].name = "transfert mémoire"; steps[n].required = YES;
    steps[n++].rc = setOneValue(ICAP_XFERMECH, TWTY_UINT16, TWSX_MEMORY);
    steps[n].name = "unité"; steps[n].required = NO;
    steps[n++].rc = setOneValue(ICAP_UNITS, TWTY_UINT16, TWUN_INCHES);
    steps[n].name = "mode couleur"; steps[n].required = YES;
    steps[n++].rc = setOneValue(ICAP_PIXELTYPE, TWTY_UINT16, pixelType);
    steps[n].name = "résolution horizontale"; steps[n].required = YES;
    steps[n++].rc = setFix32(ICAP_XRESOLUTION, dpi);
    steps[n].name = "résolution verticale"; steps[n].required = YES;
    steps[n++].rc = setFix32(ICAP_YRESOLUTION, dpi);
    steps[n].name = "recto-verso"; steps[n].required = duplex;
    steps[n++].rc = setOneValue(CAP_DUPLEXENABLED, TWTY_BOOL, duplex ? 1 : 0);
    steps[n].name = "nombre de pages"; steps[n].required = NO;
    steps[n++].rc = setOneValue(CAP_XFERCOUNT, TWTY_INT16, (TW_UINT32)(TW_UINT16)-1);
    steps[n].name = "indicateur de progression"; steps[n].required = NO;
    steps[n++].rc = setOneValue(CAP_INDICATORS, TWTY_BOOL, 0);
    for (int i = 0; i < n; i++) {
        if (steps[i].rc != TWRC_SUCCESS && steps[i].rc != TWRC_CHECKSTATUS && steps[i].required) {
            TW_UINT16 cc = conditionCode(&gSrc);
            emitError(@"setting",
                      [NSString stringWithFormat:@"Le scanner a refusé le réglage « %s ».", steps[i].name],
                      steps[i].rc, cc);
            closeEverything();
            return 1;
        }
    }

    TW_CALLBACK cb = { (TW_MEMREF)twainCallback, NULL, 0 };
    TW_UINT16 cbRc = DSM_Entry(&gApp, &gSrc, DG_CONTROL, DAT_CALLBACK, MSG_REGISTER_CALLBACK, (TW_MEMREF)&cb);
    if (gVerbose) {
        NSMutableArray *rcs = [NSMutableArray array];
        for (int i = 0; i < n; i++) [rcs addObject:@(steps[i].rc)];
        emit(@{ @"event": @"debug", @"what": @"setup", @"capRcs": rcs, @"callbackRc": @(cbRc) });
    }

    emit(@{ @"event": @"scanning" });
    TW_USERINTERFACE ui = { FALSE, FALSE, NULL };
    TW_UINT16 rc = DSM_Entry(&gApp, &gSrc, DG_CONTROL, DAT_USERINTERFACE, MSG_ENABLEDS, (TW_MEMREF)&ui);
    if (rc != TWRC_SUCCESS && rc != TWRC_CHECKSTATUS) {
        TW_UINT16 cc = conditionCode(&gSrc);
        emitError(@"enable", conditionMessage(cc), rc, cc);
        closeEverything();
        return 1;
    }
    gDSEnabled = YES;

    int pageIndex = 0;
    BOOL failed = NO;
    for (;;) {
        // Première image : la feuille doit être entraînée et numérisée (90 s max,
        // une vitre en haute résolution peut être lente).
        TW_IMAGEINFO info;
        const char *how = "";
        gXferReady = 0;
        int ready = waitForImage(pageIndex == 0 ? 90 : 15, &info, &how);
        if (gVerbose) emit(@{ @"event": @"debug", @"what": @"wait", @"result": @(ready), @"how": @(how) });
        if (ready < 0) {
            if (pageIndex == 0) {
                if (gCancel) emitError(@"cancelled", @"Scan annulé.", 0, 0);
                else emitError(@"closed", @"Le pilote du scanner a interrompu le scan.", 0, 0);
                failed = YES;
            }
            break;
        }
        if (ready == 0) {
            if (pageIndex == 0) {
                emitError(@"timeout", @"Le scanner n'a rien envoyé. Vérifiez que la feuille est bien engagée.", 0,
                          conditionCode(&gSrc));
                failed = YES;
            }
            break;
        }

        TW_SETUPMEMXFER setup;
        memset(&setup, 0, sizeof setup);
        rc = DSM_Entry(&gApp, &gSrc, DG_CONTROL, DAT_SETUPMEMXFER, MSG_GET, (TW_MEMREF)&setup);
        size_t bufSize = 1 << 20;
        if (rc == TWRC_SUCCESS && setup.Preferred != 0 && setup.Preferred != TWON_DONTCARE32) {
            bufSize = setup.Preferred;
        }
        NSMutableData *strip = [NSMutableData dataWithLength:bufSize];
        NSMutableData *pixels = [NSMutableData data];
        size_t bytesPerRow = 0, columns = 0;
        BOOL pageOK = NO;

        for (;;) {
            if (gCancel) break;
            TW_IMAGEMEMXFER x;
            memset(&x, 0, sizeof x);
            x.Compression = TWON_DONTCARE16;
            x.BytesPerRow = x.Columns = x.Rows = TWON_DONTCARE32;
            x.XOffset = x.YOffset = x.BytesWritten = TWON_DONTCARE32;
            x.Memory.Flags = TWMF_APPOWNS | TWMF_POINTER;
            x.Memory.Length = (TW_UINT32)bufSize;
            x.Memory.TheMem = (TW_MEMREF)strip.mutableBytes;
            rc = DSM_Entry(&gApp, &gSrc, DG_IMAGE, DAT_IMAGEMEMXFER, MSG_GET, (TW_MEMREF)&x);
            if (rc == TWRC_SUCCESS || rc == TWRC_XFERDONE) {
                if (x.BytesWritten != TWON_DONTCARE32 && x.BytesWritten <= bufSize) {
                    [pixels appendBytes:strip.bytes length:x.BytesWritten];
                }
                if (x.BytesPerRow != TWON_DONTCARE32 && x.BytesPerRow) bytesPerRow = x.BytesPerRow;
                if (x.Columns != TWON_DONTCARE32 && x.Columns) columns = x.Columns;
                if (rc == TWRC_XFERDONE) { pageOK = YES; break; }
            } else {
                TW_UINT16 cc = conditionCode(&gSrc);
                emitError(rc == TWRC_CANCEL ? @"cancelled" : @"transfer",
                          rc == TWRC_CANCEL ? @"Scan annulé." : conditionMessage(cc), rc, cc);
                failed = YES;
                break;
            }
        }

        if (gCancel && !pageOK) {
            if (pageIndex == 0) { emitError(@"cancelled", @"Scan annulé.", 0, 0); failed = YES; }
            break;
        }
        if (failed) break;

        int bpp = info.BitsPerPixel;
        if (bpp != 1 && bpp != 8 && bpp != 24) {
            emitError(@"format", [NSString stringWithFormat:@"Format d'image inattendu (%d bits par pixel).", bpp], 0, 0);
            failed = YES;
            break;
        }
        if (columns == 0 && info.ImageWidth > 0) columns = (size_t)info.ImageWidth;
        if (bytesPerRow == 0 && columns) bytesPerRow = (columns * (size_t)bpp + 7) / 8;
        size_t rows = bytesPerRow ? pixels.length / bytesPerRow : 0;
        if (columns == 0 || rows == 0) {
            emitError(@"empty", @"Le scanner a renvoyé une image vide.", 0, 0);
            failed = YES;
            break;
        }

        // La page est écrite et annoncée tout de suite : en mode « enchaîner »,
        // le pilote attend ensuite la feuille suivante pendant une trentaine de
        // secondes avant de répondre à ENDXFER.
        pageIndex++;
        NSString *path = [outDir stringByAppendingPathComponent:
                          [NSString stringWithFormat:@"page-%04d.png", pageIndex]];
        double realDpi = fix32ToDouble(info.XResolution);
        if (realDpi < 1) realDpi = dpi;
        if (!writePNG(pixels, columns, rows, bytesPerRow, bpp, realDpi, path)) {
            emitError(@"write", @"Impossible d'écrire l'image temporaire sur le disque.", 0, 0);
            failed = YES;
            break;
        }
        emit(@{ @"event": @"page", @"index": @(pageIndex), @"path": path,
                @"width": @(columns), @"height": @(rows), @"bitsPerPixel": @(bpp), @"dpi": @(realDpi) });

        gPagesDone = pageIndex;
        TW_PENDINGXFERS pending;
        memset(&pending, 0, sizeof pending);
        TW_UINT16 endRc = DSM_Entry(&gApp, &gSrc, DG_CONTROL, DAT_PENDINGXFERS, MSG_ENDXFER, (TW_MEMREF)&pending);
        if (gVerbose) emit(@{ @"event": @"debug", @"what": @"endxfer", @"rc": @(endRc), @"pending": @(pending.Count) });
        if (gCancel) break;   // arrêt demandé : on garde les pages reçues
        if (endRc != TWRC_SUCCESS || pending.Count == 0) break;
    }
    pumpEvents(0.2);

    closeEverything();
    if (failed) return 1;
    emit(@{ @"event": @"done", @"pages": @(pageIndex), @"stopped": gCancel ? @YES : @NO });
    return 0;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        installStopHandler();
        installWindowShim();
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];

        NSArray<NSString *> *args = [NSProcessInfo processInfo].arguments;
        NSString *command = args.count > 1 ? args[1] : @"";

        for (NSUInteger i = 2; i + 1 < args.count; i++) {
            if ([args[i] isEqualToString:@"--source"]) gSourceName = args[i + 1];
        }

        if ([command isEqualToString:@"list"]) return runList();
        if ([command isEqualToString:@"status"]) return runStatus();

        if ([command isEqualToString:@"scan"]) {
            NSString *mode = @"color", *outDir = nil;
            int dpi = 200, waitSeconds = 0;
            BOOL duplex = NO;
            for (NSUInteger i = 2; i < args.count; i++) {
                NSString *a = args[i];
                if ([a isEqualToString:@"--duplex"]) duplex = YES;
                else if ([a isEqualToString:@"--verbose"]) gVerbose = YES;
                else if ([a isEqualToString:@"--mode"] && i + 1 < args.count) mode = args[++i];
                else if ([a isEqualToString:@"--dpi"] && i + 1 < args.count) dpi = args[++i].intValue;
                else if ([a isEqualToString:@"--out"] && i + 1 < args.count) outDir = args[++i];
                else if ([a isEqualToString:@"--wait"] && i + 1 < args.count) waitSeconds = args[++i].intValue;
                else if ([a isEqualToString:@"--source"] && i + 1 < args.count) i++; // déjà lu
            }
            if (!outDir || dpi < 72 || dpi > 600) {
                emitError(@"usage", @"Paramètres de scan invalides.", 0, 0);
                return 64;
            }
            return runScan(mode, dpi, duplex, waitSeconds, outDir);
        }

        fprintf(stderr, "usage: twainscan list | status [--source NOM] | scan [--source NOM] --mode color|gray|bw --dpi N [--duplex] [--wait S] --out DOSSIER\n");
        return 64;
    }
}
