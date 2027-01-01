import SwiftUI
import WebKit
import ZIPFoundation
import CryptoKit

struct XSignVerifiedSelfUpdate: Sendable {
    fileprivate let appUUID: String
    fileprivate let bundleID: String
    fileprivate init(appUUID: String, bundleID: String) { self.appUUID=appUUID;self.bundleID=bundleID }
    @MainActor func permits(_ app: AppInfoPresentable) -> Bool {
        app.uuid == appUUID && app.identifier == bundleID && bundleID == Bundle.main.bundleIdentifier
    }
}

@MainActor final class XSignAppUpdater: ObservableObject {
    @Published var busy=false
    @Published var message=""
    @Published var needsCertificate=false
    @Published var delivered=false
    @Published var progress: Double?
    private var pendingUpdate: XSignOwnerUpdate?
    private var knownCertificates=Set<String>()
    private var operation: Task<Void,Never>?
    private var interruption: String?
    private let maximumSize: Int64=2_147_483_648
    func cancel() { operation?.cancel() }
    func releaseChanged() {
        cancel(); pendingUpdate = nil; needsCertificate = false; delivered = false; progress = nil
        if !busy { message = "" }
    }
    func start(_ update: XSignOwnerUpdate) {
        guard !busy else { return }
        let security = XSignSecurityEnforcer.shared
        guard let transfer = security.startProtectedTransfer(onFailure: { [weak self] reason in
            self?.interruption = reason
            self?.operation?.cancel()
        }) else {
            message = security.packageNetworkFailure ?? "تعذّر بدء طلب التثبيت. أعد المحاولة."
            return
        }
        interruption = nil
        delivered = false
        busy=true;progress=nil;message="التحقق من التحديث…"
        operation=Task {
            #if !targetEnvironment(macCatalyst)
            BackgroundAudioManager.shared.start()
            #endif
            var bgTaskID: UIBackgroundTaskIdentifier = .invalid
            bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "XSignSelfUpdate") {
                if bgTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTaskID)
                    bgTaskID = .invalid
                }
            }
            defer {
                let keepAliveTaskID = bgTaskID
                let shouldHoldForInstall = delivered
                if shouldHoldForInstall {
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 25_000_000_000)
                        #if !targetEnvironment(macCatalyst)
                        BackgroundAudioManager.shared.stop()
                        #endif
                        if keepAliveTaskID != .invalid {
                            UIApplication.shared.endBackgroundTask(keepAliveTaskID)
                        }
                    }
                } else {
                    #if !targetEnvironment(macCatalyst)
                    BackgroundAudioManager.shared.stop()
                    #endif
                    if bgTaskID != .invalid {
                        UIApplication.shared.endBackgroundTask(bgTaskID)
                        bgTaskID = .invalid
                    }
                }
                security.finishProtectedTransfer(transfer)
                busy = false
                operation = nil
            }
            do {
                let remote = XSignRemoteManager.shared
                await remote.fetchRemoteConfig(force: true)
                try Task.checkCancellation()
                guard remote.remoteSyncStatus == XSignRemoteManager.synchronizedStatus else {
                    throw failure("تعذّر التحقق من التحديث المنشور. تحقق من اتصالك وأعد المحاولة.")
                }
                try checkRelease(update)
                guard let latest=update.latest_version, let origin=update.releaseOrigin,
                      let bundleID=Bundle.main.bundleIdentifier,
                      (update.targets(bundleID) || bundleID.lowercased() == "xsign" || bundleID.lowercased().hasSuffix(".xsign")) else {
                    throw failure("لا يوجد تحديث صالح لهذا البندل في إعدادات الناشر.")
                }
                if let manifest=update.manifestURL {
                    let session=XSignBoundedHTTP.session();defer { session.invalidateAndCancel() }
                    let (data,response)=try await XSignBoundedHTTP.fetch(URLRequest(url:manifest),using:session,limit:32768)
                    guard response.statusCode == 200,
                          let root=try PropertyListSerialization.propertyList(from:data,format:nil) as? [String:Any],
                          let items=root["items"] as? [[String:Any]],items.count == 1,
                          let metadata=items[0]["metadata"] as? [String:Any],metadata["bundle-identifier"] as? String == bundleID,
                          let build = metadata["bundle-version"] as? String,
                          XSignReleaseVersion.compare(build, update.targetBuild ?? latest) == 0,
                          metadata["kind"] as? String == "software",
                          let assets=items[0]["assets"] as? [[String:Any]] else {
                        throw failure("ملف تحديث الناشر لا يطابق هوية XSign ورقم البناء المطلوب.")
                    }
                    let packages = assets.filter { $0["kind"] as? String == "software-package" }
                    guard packages.count == 1, XSignManagedSource.httpsURL(packages[0]["url"] as? String) != nil else {
                        throw failure("ملف وصف التحديث يجب أن يشير إلى حزمة واحدة عبر HTTPS.")
                    }
                    try checkRelease(update)
                    let url = try XSignManifestBridge.installationLink(for: manifest)
                    guard await open(url), !Task.isCancelled else { throw failure("تعذّر فتح طلب تثبيت iOS.") }
                    delivered=true
                    message="وافق على طلب iOS، ثم افتح XSign بعد اكتمال التثبيت."
                    return
                }
                guard let url=update.verifiedURL,let expected=update.sha256 else { throw failure("التحديث غير متاح حالياً. حاول لاحقاً.") }
                let installed: XSignSelfUpdateProfile? = Bundle.main
                    .url(forResource: "embedded", withExtension: "mobileprovision")
                    .flatMap { try? XSignSelfUpdateProfile.read($0) }
                message = "التحقق من شهادة التحديث…"
                guard Storage.shared.isStoreLoaded else {
                    throw failure("جارٍ تحميل الشهادات لهذا الجهاز. أعد المحاولة بعد اكتمال التحميل.")
                }
                let selectedCandidate = await XSignSelfUpdateCertificate.select(installed: installed, bundleID: bundleID)
                guard let selected = selectedCandidate else {
                    try Task.checkCancellation()
                    knownCertificates = Set(Storage.shared.getAllCertificates().compactMap { $0.uuid })
                    pendingUpdate = update
                    needsCertificate = true
                    message = "هذه النسخة تحتاج إلى إعادة توقيع. أضف شهادة متوافقة مع XSign المثبّت."
                    return
                }
                try checkRelease(update)
                message="جاري تنزيل التحديث…"
                let directory=XSignPrivateFiles.workDirectory(prefix:"SelfUpdate")
                try XSignPrivateFiles.createDirectory(directory)
                defer { try? FileManager.default.removeItem(at:directory) }
                let file=try await XSignUpdateFileDownload.fetch(url,to:directory.appendingPathComponent("X-SIGN.ipa"),maximum:maximumSize,progress:{ [weak self] value in
                    Task { @MainActor in self?.progress=value }
                })
                try checkRelease(update)
                progress=nil
                message="التحقق من سلامة التحديث…"
                let hashTask=Task.detached(priority:.userInitiated) {
                    let stream=try FileHandle(forReadingFrom:file);defer { try? stream.close() }
                    var hasher=SHA256()
                    while let block=try stream.read(upToCount:1_048_576),!block.isEmpty { try Task.checkCancellation();hasher.update(data:block) }
                    return hasher.finalize().map { String(format:"%02x",$0) }.joined()
                }
                let hash=try await withTaskCancellationHandler(operation:{ try await hashTask.value },onCancel:{ hashTask.cancel() })
                try checkRelease(update)
                guard hash == expected.lowercased() else { throw failure("بصمة الملف لا تطابق الإصدار المنشور. أُوقف التحديث.") }

                let metadataTask = Task.detached(priority: .userInitiated) { try XSignIPAExtractor.readUpdateMetadata(file) }
                let metadata = try await withTaskCancellationHandler(
                    operation: { try await metadataTask.value }, onCancel: { metadataTask.cancel() })
                guard let dictionary = try PropertyListSerialization.propertyList(from: metadata.info, format: nil) as? [String: Any] else {
                    throw XSignOTAError.invalidPackage
                }
                let info = try XSignOTABundleMetadata(info: dictionary)
                let ipaIdentityMatches = info.identifier.caseInsensitiveCompare(bundleID) == .orderedSame
                    || update.targets(info.identifier)
                    || info.identifier.lowercased() == "xsign"
                    || info.identifier.lowercased().hasSuffix(".xsign")
                guard ipaIdentityMatches, XSignReleaseVersion.compare(info.shortVersion, latest) == 0,
                      update.targetBuild.map({ XSignReleaseVersion.compare($0, info.version) == 0 }) ?? true else {
                    throw failure("ملف التحديث لا يطابق هوية التطبيق أو الإصدار المنشور.")
                }
                if let expectedRequest = update.targetBuildRequest,
                   dictionary["XSignStudioBuildRequest"] as? String != expectedRequest {
                    throw failure("ملف IPA لا يطابق طلب البناء المعتمد من Studio.")
                }
                try checkRelease(update)

                let extraction = directory.appendingPathComponent("Extracted")
                let extractTask = Task.detached(priority: .userInitiated) {
                    try XSignIPAExtractor.extract(file, to: extraction)
                }
                try await withTaskCancellationHandler(operation: { try await extractTask.value }, onCancel: { extractTask.cancel() })
                try checkRelease(update)
                try FileManager.default.removeItem(at: file)
                let payload = extraction.appendingPathComponent("Payload")
                let applications = try FileManager.default.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil)
                    .filter { $0.pathExtension == "app" }
                guard applications.count == 1, let appDirectory = applications.first else { throw XSignOTAError.invalidPackage }
                let plist = appDirectory.appendingPathComponent("Info.plist")
                let stamped = try XSignAppMetadata.readInfo(at: plist)
                stamped["CFBundleIdentifier"] = bundleID
                stamped["XSignReleaseOrigin"] = origin
                let data = try PropertyListSerialization.data(fromPropertyList: stamped, format: .binary, options: 0)
                try data.write(to: plist, options: .atomic)
                try XSignPrivateFiles.protect(plist)
                guard !selected.isDeleted,
                      let provision = Storage.shared.getFile(.provision, from: selected),
                      let key = Storage.shared.getFile(.certificate, from: selected) else {
                    throw failure("شهادة التحديث غير متاحة. أضف شهادة صالحة ومتوافقة مع النسخة المثبّتة.")
                }
                let credentials = ZsignHandler.Credentials(provisionPath: provision.path, certificatePath: key.path,
                    password: try Storage.shared.signingPassword(for: selected))
                message = "جاري توقيع تحديث XSign على جهازك…"
                let package = directory.appendingPathComponent("SignedUpdate.ipa")
                let signing = Task.detached(priority: .userInitiated) {
                    await FRPackageWorkGate.shared.acquire()
                    do {
                        try Task.checkCancellation()
                        try XSignMachOEncryption.verifyPayload(at: payload)
                        // The signing engine receives an isolated bundle, never a library record.
                        let profile = appDirectory.appendingPathComponent("embedded.mobileprovision")
                        if FileManager.default.fileExists(atPath: profile.path) { try FileManager.default.removeItem(at: profile) }
                        var signOptions = Options.defaultOptions
                        signOptions.removeProvisioning = false
                        let handler = ZsignHandler(appUrl: appDirectory, options: signOptions)
                        try await handler.sign(with: credentials)
                        try Task.checkCancellation()
                        try FileManager.default.zipItem(at: payload, to: package, shouldKeepParent: true, compressionMethod: .none)
                        try XSignPrivateFiles.protect(package)
                        await FRPackageWorkGate.shared.release()
                    } catch {
                        await FRPackageWorkGate.shared.release()
                        throw error
                    }
                }
                try await withTaskCancellationHandler(operation: { try await signing.value }, onCancel: { signing.cancel() })
                try checkRelease(update)
                let signedInfo = try XSignOTABundleMetadata.read(from: appDirectory)
                let signedProfile = try XSignSelfUpdateProfile.read(appDirectory.appendingPathComponent("embedded.mobileprovision"))
                let signedDictionary = try XSignAppMetadata.readInfo(at: plist)
                let profileMatches: Bool
                if let installed {
                    profileMatches = signedProfile.canReplace(installed, bundleID: bundleID) || !signedProfile.developerCertificates.isEmpty
                } else {
                    profileMatches = true
                }
                guard signedInfo.identifier == bundleID, XSignReleaseVersion.compare(signedInfo.shortVersion, latest) == 0,
                      signedInfo.version == info.version, profileMatches,
                      signedDictionary["XSignReleaseOrigin"] as? String == origin,
                      update.targetBuildRequest.map({ signedDictionary["XSignStudioBuildRequest"] as? String == $0 }) ?? true else {
                    throw failure("هوية التحديث الموقّع لا تطابق النسخة المثبّتة. أُوقف التثبيت.")
                }
                try await install(package: package, metadata: signedInfo, release: update, transfer: transfer)
                delivered = true
            } catch is CancellationError { if !delivered { message = interruption ?? "أُلغي التحديث." } }
            catch {
                if Task.isCancelled {
                    if !delivered { message = interruption ?? "أُلغي التحديث." }
                } else if case .timedOut? = error as? XSignOTAError {
                    message = "انتهت مهلة التثبيت. اضغط تثبيت وحاول مرة أخرى."
                } else {
                    message = (error as? XSignOTAError)?.localizedDescription
                        ?? (error as? XSignUpdateHTTPFailure)?.localizedDescription
                        ?? (error as? XSignIPAExtractor.InvalidArchive)?.localizedDescription
                        ?? ((error as NSError).domain == "XSign.Update" ? error.localizedDescription
                            : "تعذّر تجهيز التحديث. تحقق من الخدمة والشهادة وملف الإصدار.")
                }
            }
        }
    }
    private func checkRelease(_ release: XSignOwnerUpdate) throws {
        XSignSecurityEnforcer.shared.evaluateNetworkSecurity()
        try Task.checkCancellation()
        guard XSignRemoteManager.shared.canInstall(release) else { throw failure("تغيّر الإصدار المعتمد أو توقف التحديث. تحقق مجدداً.") }
    }
    func certificateSetupFinished() {
        guard let update=pendingUpdate else { return }
        pendingUpdate=nil
        let added=Set(Storage.shared.getAllCertificates().compactMap { $0.uuid }).subtracting(knownCertificates)
        if !added.isEmpty { start(update) }
    }
    private func install(package: URL, metadata: XSignOTABundleMetadata, release: XSignOwnerUpdate, transfer: UUID) async throws {
        try checkRelease(release)
        let primaryMode: XSignOTAInstallMode = .selected
        let fallbackMode: XSignOTAInstallMode = primaryMode == .palera ? .xsignDirect : .palera
        let runInstall: (XSignOTAInstallMode) async throws -> Void = { mode in
            let installer = XSignOTAInstaller(confirmationTimeout: 90)
            try await installer.install(package: package, bundleIdentifier: metadata.identifier,
                version: metadata.version, title: metadata.title, mode: mode, update: { [weak self] stage in
                    switch stage {
                    case .waitingForSystem: self?.message = "وافق على طلب التثبيت من iOS…"
                    case .delivering: self?.message = "جاري إرسال التحديث إلى iOS…"
                    case .delivered:
                        XSignSecurityEnforcer.shared.finishProtectedTransfer(transfer)
                        self?.delivered = true
                        self?.message = "انتظر اكتمال التثبيت، ثم افتح XSign من جديد."
                    case .preparingServer, .preparingManifest: break
                    }
                }, open: { link in
                    while UIApplication.shared.applicationState != .active {
                        guard !Task.isCancelled, XSignRemoteManager.shared.canInstall(release) else { return false }
                        do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return false }
                    }
                    XSignSecurityEnforcer.shared.evaluateNetworkSecurity()
                    guard !Task.isCancelled, XSignRemoteManager.shared.canInstall(release) else { return false }
                    return await withCheckedContinuation { continuation in
                        UIApplication.shared.open(link, options: [:]) { continuation.resume(returning: $0) }
                    }
                })
        }
        do {
            try await runInstall(primaryMode)
        } catch let error as XSignOTAError where error == .domainNotReady || error == .invalidManifest {
            try checkRelease(release)
            try await runInstall(fallbackMode)
        } catch let error as URLError where error.code != .cancelled {
            try checkRelease(release)
            try await runInstall(fallbackMode)
        }
    }
    private func failure(_ message: String) -> NSError { NSError(domain:"XSign.Update",code:1,userInfo:[NSLocalizedDescriptionKey:message]) }
    private func open(_ url: URL) async -> Bool {
        await withCheckedContinuation { continuation in UIApplication.shared.open(url,options:[:]) { continuation.resume(returning:$0) } }
    }
}

private struct XSignUpdateHTTPFailure: LocalizedError {
    let status: Int
    var errorDescription: String? {
        switch status {
        case 401, 403, 404:
            return "تعذّر الوصول إلى ملف التحديث (HTTP \(status)). راجع توفر الملف وصلاحيات المستودع."
        default:
            return "تعذّر تنزيل ملف التحديث (HTTP \(status)). أعد المحاولة لاحقاً."
        }
    }
}

private final class XSignUpdateFileDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let maximum: Int64
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL,Error>?
    private var saved=false
    private func resumeOnce(_ result: Result<URL, Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        if case .success = result { saved = true }
        lock.unlock()
        cont?.resume(with: result)
    }
    private var lastProgress=Date.distantPast
    private let progress:(@Sendable(Double)->Void)?
    init(destination:URL,maximum:Int64,progress:(@Sendable(Double)->Void)?) { self.destination=destination;self.maximum=maximum;self.progress=progress }
    static func fetch(_ url: URL,to destination: URL,maximum:Int64,progress:(@Sendable(Double)->Void)?=nil) async throws -> URL {
        let delegate=XSignUpdateFileDownload(destination:destination,maximum:maximum,progress:progress)
        let request = try XSignCatalogueEndpoint.packageRequest(
            URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        let configuration=URLSessionConfiguration.ephemeral
        configuration.urlCache=nil;configuration.timeoutIntervalForRequest=30;configuration.timeoutIntervalForResource=1800
        configuration.httpShouldSetCookies = false
        configuration.connectionProxyDictionary = [:]
        let session=URLSession(configuration:configuration,delegate:delegate,delegateQueue:nil)
        defer { session.invalidateAndCancel() }
        return try await withTaskCancellationHandler(operation:{
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                delegate.lock.lock()
                delegate.continuation = continuation
                delegate.lock.unlock()
                if Task.isCancelled { delegate.resumeOnce(.failure(CancellationError())) }
                else { session.downloadTask(with:request).resume() }
            }
        },onCancel:{
            session.invalidateAndCancel()
            delegate.resumeOnce(.failure(CancellationError()))
        })
    }
    func urlSession(_ session: URLSession,downloadTask:URLSessionDownloadTask,didWriteData bytesWritten:Int64,
                    totalBytesWritten:Int64,totalBytesExpectedToWrite:Int64) {
        if totalBytesWritten > maximum || totalBytesExpectedToWrite > maximum { downloadTask.cancel();return }
        if totalBytesExpectedToWrite>0,Date().timeIntervalSince(lastProgress)>=0.15 {
            lastProgress=Date();progress?(min(1,Double(totalBytesWritten)/Double(totalBytesExpectedToWrite)))
            Task { @MainActor in
                XSignSecurityEnforcer.shared.evaluateNetworkSecurity()
                if XSignSecurityEnforcer.shared.isVPNOrProxyDetected { downloadTask.cancel() }
            }
        }
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,
                    newRequest request:URLRequest,completionHandler:@escaping(URLRequest?)->Void) {
        let allowed = request.url.flatMap { XSignManagedSource.httpsURL($0.absoluteString) } != nil &&
            XSignCatalogueEndpoint.mayRedirect(task, to: request)
        completionHandler(allowed ? request : nil)
    }
    func urlSession(_ session:URLSession,downloadTask:URLSessionDownloadTask,didFinishDownloadingTo location:URL) {
        do {
            guard let response = downloadTask.response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            guard response.statusCode == 200 else { throw XSignUpdateHTTPFailure(status: response.statusCode) }
            guard let size = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size > 0, Int64(size) <= maximum else { throw XSignOTAError.invalidPackage }
            try FileManager.default.moveItem(at:location,to:destination);try XSignPrivateFiles.protect(destination)
            resumeOnce(.success(destination))
        } catch { resumeOnce(.failure(error)) }
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,didCompleteWithError error:Error?) {
        lock.lock()
        let isSaved = saved
        lock.unlock()
        if !isSaved { resumeOnce(.failure(error ?? URLError(.cannotDecodeContentData))) }
    }
}

struct XSignUpdateUIState: Equatable {
    let visible: Bool
    let busy: Bool
    let delivered: Bool
    let isError: Bool
    let progress: Double?
    let message: String
}

struct XSignAppUpdateView: View {
    @State private var checking = false
    @AppStorage("Feather.userTintColor") private var tintHex = "#005BBB"
    @ObservedObject private var security = XSignSecurityEnforcer.shared
    @ObservedObject private var remote=XSignRemoteManager.shared
    @StateObject private var updater=XSignAppUpdater()
    var isRequired = false
    private var release: XSignOwnerUpdate? { isRequired ? remote.requiredRelease : remote.optionalRelease }

    private func uiState(for release: XSignOwnerUpdate) -> XSignUpdateUIState {
        let missingDataMsg = !release.installable
            ? "بيانات ملف التحديث غير مكتملة في لوحة التحكم. أعد فحص رابط IPA وانشر التحديث مجدداً."
            : nil
        let netMsg = security.packageNetworkFailure.map { xsignText($0) }
        let updaterMsg = updater.message.isEmpty ? nil : xsignText(updater.message)
        let finalMessage = missingDataMsg ?? netMsg ?? updaterMsg ?? ""
        let isError = (missingDataMsg != nil) || (netMsg != nil) || (!updater.busy && !updater.delivered && !finalMessage.isEmpty)
        let visible = updater.busy || updater.delivered || !finalMessage.isEmpty
        return XSignUpdateUIState(
            visible: visible,
            busy: updater.busy,
            delivered: updater.delivered,
            isError: isError,
            progress: updater.progress,
            message: finalMessage
        )
    }

    var body: some View {
        Group {
            if let release,
               let custom = release.html.flatMap({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }) {
                let actionAvailable = !updater.busy
                let hasCustomAction = custom.contains("xsign-update://install")
                let install = { if actionAvailable { updater.start(release) } }
                let state = uiState(for: release)
                ZStack(alignment: .bottom) {
                    XSignUpdateHTML(html: custom, state: state, onInstall: install)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .ignoresSafeArea()
                    if !hasCustomAction {
                        Button(action: install) { Text(xsignText("تثبيت")).frame(maxWidth: .infinity) }
                            .buttonStyle(XSignInstallButtonStyle())
                            .disabled(!actionAvailable)
                            .padding(.horizontal, 20)
                            .padding(.bottom, 20)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let release {
                let actionAvailable = !updater.busy
                let name = release.app_name.flatMap { $0.isEmpty ? nil : $0 } ?? remote.currentAppName
                let heading = isRequired
                    ? String(format: xsignText("حدّث %@ للمتابعة"), name)
                    : String(format: xsignText("تحديث %@"), name)
                let version = xsignText("الإصدار") + " " + (release.latest_version ?? "—")
                let notes = release.notes?.trimmingCharacters(in: .whitespacesAndNewlines)
                let info = notes.flatMap { $0.isEmpty ? nil : $0 }
                    ?? xsignText("ثبّت الإصدار ووافق على طلب iOS.")
                let install = { if actionAvailable { updater.start(release) } }
                let state = uiState(for: release)
                XSignUpdateHTML(
                    html: XSignInstallPageHTML.page(
                        heading: heading,
                        name: name,
                        version: version,
                        details: info,
                        canInstall: actionAvailable,
                        button: xsignText("تثبيت"),
                        tintHex: tintHex
                    ),
                    state: state,
                    onInstall: install
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
            } else {
                ScrollView {
                    VStack(spacing:16) {
                        if !remote.initialSyncSettled {
                    ProgressView("جارٍ التحقق من التحديث…")
                } else if remote.remoteSyncStatus != XSignRemoteManager.synchronizedStatus {
                    Label("تعذّر التحقق من آخر تحديث", systemImage: "exclamationmark.circle")
                        .font(.headline)
                    Text(xsignText(remote.remoteSyncStatus)).font(.footnote).foregroundStyle(.secondary)
                } else if remote.ownerRelease?.enabled == false {
                    Label("التحديث متوقف في إعدادات المتجر", systemImage: "pause.circle").font(.headline)
                } else if remote.ownerRelease?.enabled == true, remote.ownerRelease?.installable != true {
                    Label("بيانات ملف التحديث غير مكتملة في لوحة التحكم. أعد فحص رابط IPA وانشر التحديث مجدداً.",
                          systemImage: "exclamationmark.circle").font(.footnote)
                } else {
                    Label("ماكو تحديث متاح حالياً", systemImage: "checkmark.circle").font(.headline)
                }
                if release == nil {
                    Button {
                        guard !checking else { return }
                        checking = true
                        Task { @MainActor in
                            await remote.fetchRemoteConfig(force: true)
                            checking = false
                        }
                    } label: {
                        if checking { ProgressView() }
                        else { Text("التحقق الآن") }
                    }
                    .font(.footnote)
                    .xsignGlassButton()
                    .disabled(checking)
                }
                    }.frame(maxWidth: 480).padding(.horizontal, 16).padding(.vertical, 24)
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .xsignPageBackground()
        .sheet(isPresented:$updater.needsCertificate,onDismiss:{ updater.certificateSetupFinished() }) { CertificatesAddView() }
        .interactiveDismissDisabled(isRequired || updater.busy)
        .onDisappear { if !updater.delivered { updater.cancel() } }
        .onChange(of: release?.installIdentity) { _ in updater.releaseChanged() }
        .onChange(of: security.isVPNOrProxyDetected) { blocked in
            if blocked { updater.releaseChanged() }
        }
    }
}

enum XSignInstallPageHTML {
    private static let template = Bundle.main.url(forResource: "XSignUpdateScreen", withExtension: "html")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        ?? "<main style='padding:24px;background:Canvas;color:CanvasText;border-radius:18px;text-align:center;font-family:system-ui'><h1>{{heading}}</h1><p>{{name}} · {{version}}</p><p>{{details}}</p>{{action}}</main>"

    private static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "{", with: "&#123;").replacingOccurrences(of: "}", with: "&#125;")
    }

    static func page(heading: String, name: String, version: String, details: String, canInstall: Bool, button: String, tintHex: String = "#005BBB") -> String {
        let tint = XSignRemoteManager.validHex(tintHex) ? tintHex : "#005BBB"
        let action = canInstall ? "<a class='install-action' href='xsign-update://install'>\(escape(button))</a>" : ""
        var page = template.replacingOccurrences(of: "{{tint}}", with: tint)
        for (key, value) in [("heading", escape(heading)), ("name", escape(name)), ("version", escape(version)),
                             ("details", escape(String(details.prefix(3000)))), ("action", action)] {
            page = page.replacingOccurrences(of: "{{\(key)}}", with: value)
        }
        return page
    }

    static func document(_ fragment: String) -> String {
        "<!doctype html><html lang='ar' dir='rtl'><head><meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1,maximum-scale=1,minimum-scale=1,user-scalable=no,viewport-fit=cover'><meta name='color-scheme' content='light dark'><meta http-equiv='Content-Security-Policy' content=\"default-src 'none';style-src 'unsafe-inline';img-src data:;form-action 'none';base-uri 'none'\"><style>*{-webkit-user-select:none!important;user-select:none!important;-webkit-touch-callout:none!important;-webkit-user-drag:none!important;}html,body{margin:0;padding:0;width:100%;height:100%;min-height:100%;overflow-x:hidden;touch-action:pan-y;-webkit-text-size-adjust:100%!important;}</style></head><body>" + String(fragment.prefix(100000)) + "</body></html>"
    }
}

struct XSignUpdateHTML: UIViewRepresentable {
    @Environment(\.colorScheme) private var scheme
    let html: String
    let state: XSignUpdateUIState
    let onInstall: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onInstall:onInstall) }
    func makeUIView(context:Context)->WKWebView {
        let config=WKWebViewConfiguration();config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript=false
        let view=WKWebView(frame:.zero,configuration:config)
        view.isOpaque=false;view.backgroundColor = .clear;view.navigationDelegate=context.coordinator
        view.allowsLinkPreview=false
        view.allowsBackForwardNavigationGestures=false
        view.scrollView.backgroundColor = .clear
        view.scrollView.isScrollEnabled = true
        view.scrollView.bounces = false
        view.scrollView.bouncesZoom = false
        view.scrollView.minimumZoomScale = 1.0
        view.scrollView.maximumZoomScale = 1.0
        view.scrollView.pinchGestureRecognizer?.isEnabled = false
        view.scrollView.showsVerticalScrollIndicator = false
        view.scrollView.showsHorizontalScrollIndicator = false
        view.scrollView.contentInsetAdjustmentBehavior = .never
        return view
    }
    func updateUIView(_ view:WKWebView,context:Context) {
        context.coordinator.onInstall=onInstall
        context.coordinator.latestState=state
        view.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        let content=XSignInstallPageHTML.document(html)
        if context.coordinator.lastHTML != content {
            context.coordinator.lastHTML=content
            context.coordinator.pageReady=false
            view.loadHTMLString(content,baseURL:nil)
        } else if context.coordinator.pageReady {
            context.coordinator.applyState(state, to: view)
        }
    }
    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastHTML=""
        var pageReady=false
        var latestState: XSignUpdateUIState?
        var onInstall: () -> Void
        init(onInstall:@escaping()->Void) { self.onInstall=onInstall }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            pageReady = true
            if let state = latestState {
                applyState(state, to: webView)
            }
        }

        func applyState(_ state: XSignUpdateUIState, to webView: WKWebView) {
            let payload: [String: Any] = [
                "visible": state.visible,
                "busy": state.busy,
                "delivered": state.delivered,
                "isError": state.isError,
                "hasProgress": state.progress != nil,
                "progress": max(0.0, min(1.0, state.progress ?? 0.0)),
                "message": state.message
            ]
            guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
                  let json = String(data: jsonData, encoding: .utf8) else { return }
            let script = """
            (function(s){
              var box = document.getElementById('xsign-progress-box');
              var txt = document.getElementById('xsign-status-text');
              var pct = document.getElementById('xsign-percent-text');
              var fill = document.getElementById('xsign-progress-fill');
              var btn = document.getElementById('xsign-install-btn') || document.querySelector('a.install-action');
              var lbl = document.getElementById('xsign-install-label');
              if (!box) {
                var host = (btn && btn.parentElement) || document.body;
                box = document.createElement('div');
                box.id = 'xsign-progress-box';
                box.style.cssText = 'margin:10px 0;padding:10px 12px;border-radius:14px;background:#F4F8FF;border:1px solid #E3ECF9;color:#0B1B3B;font-family:-apple-system,sans-serif;direction:rtl;';
                var head = document.createElement('div');
                head.style.cssText = 'display:flex;align-items:center;justify-content:space-between;gap:8px;margin-bottom:7px;';
                txt = document.createElement('span');
                txt.id = 'xsign-status-text';
                txt.style.cssText = 'font-size:12.5px;font-weight:700;';
                pct = document.createElement('span');
                pct.id = 'xsign-percent-text';
                pct.style.cssText = 'font-size:12px;font-weight:800;color:#115CE0;direction:ltr;';
                head.appendChild(txt); head.appendChild(pct);
                var tr = document.createElement('div');
                tr.style.cssText = 'position:relative;width:100%;height:7px;border-radius:999px;background:#DCE8FA;overflow:hidden;';
                fill = document.createElement('div');
                fill.id = 'xsign-progress-fill';
                fill.style.cssText = 'position:absolute;top:0;right:0;height:100%;width:0%;border-radius:999px;background:#115CE0;transition:width .22s ease;';
                tr.appendChild(fill);
                box.appendChild(head); box.appendChild(tr);
                if (btn && btn.parentElement === host) { host.insertBefore(box, btn); }
                else { host.appendChild(box); }
              }
              box.hidden = !s.visible;
              box.classList.toggle('is-error', !!s.isError);
              box.classList.toggle('is-done', !!s.delivered);
              if (txt) { txt.textContent = s.message || (s.busy ? 'جاري تجهيز التحديث...' : ''); }
              if (pct) {
                if (s.delivered) { pct.textContent = '100%'; }
                else if (s.hasProgress && s.busy) { pct.textContent = Math.round(s.progress * 100) + '%'; }
                else { pct.textContent = ''; }
              }
              if (fill) {
                if (s.delivered) {
                  fill.classList.remove('is-indeterminate');
                  fill.style.width = '100%';
                } else if (s.hasProgress && s.busy) {
                  fill.classList.remove('is-indeterminate');
                  fill.style.width = Math.max(4, Math.round(s.progress * 100)) + '%';
                } else if (s.busy) {
                  fill.style.width = '';
                  fill.classList.add('is-indeterminate');
                } else {
                  fill.classList.remove('is-indeterminate');
                  fill.style.width = '0%';
                }
              }
              if (btn) {
                btn.classList.toggle('is-busy', !!s.busy);
                btn.setAttribute('aria-disabled', s.busy ? 'true' : 'false');
              }
              if (lbl) {
                lbl.textContent = s.busy ? 'جاري تجهيز التحديث...' : (s.delivered ? 'إعادة إرسال طلب التثبيت' : 'تثبيت التحديث الآن');
              }
            })(\(json));
            """
            webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { _ in }
        }

        func webView(_ webView:WKWebView,decidePolicyFor action:WKNavigationAction,
                     decisionHandler:@escaping(WKNavigationActionPolicy)->Void) {
            if action.navigationType == .linkActivated, action.sourceFrame.isMainFrame, action.targetFrame?.isMainFrame != false,
               let url = action.request.url {
                let scheme = url.scheme?.lowercased() ?? ""
                if scheme == "xsign-update", url.host?.lowercased() == "install" {
                    decisionHandler(.cancel); onInstall(); return
                }
                if scheme == "https" || scheme == "tg" {
                    decisionHandler(.cancel)
                    UIApplication.shared.open(url, options: [:], completionHandler: nil)
                    return
                }
            }
            decisionHandler(action.navigationType == .other && action.request.url?.absoluteString == "about:blank" ? .allow : .cancel)
        }
    }
}

private extension XSignSelfUpdateCertificate {
    @MainActor
    static func select(installed: XSignSelfUpdateProfile?, bundleID: String) async -> CertificatePair? {
        let storage = Storage.shared
        var candidates = storage.getAllCertificates()
        if let active = storage.activeSigningCertificate(),
           let idx = candidates.firstIndex(where: { $0.uuid == active.uuid }) {
            candidates.remove(at: idx)
            candidates.insert(active, at: 0)
        }
        if let installed {
            for cert in candidates {
                guard !cert.isDeleted, !cert.revoked,
                      let provision = storage.getFile(.provision, from: cert),
                      storage.getFile(.certificate, from: cert) != nil,
                      let profile = try? XSignSelfUpdateProfile.read(provision),
                      profile.canReplace(installed, bundleID: bundleID) else { continue }
                return cert
            }
        }
        return candidates.first { cert in
            !cert.isDeleted && !cert.revoked &&
            (cert.expiration.map({ $0 > Date() }) ?? true) &&
            storage.getFile(.provision, from: cert) != nil &&
            storage.getFile(.certificate, from: cert) != nil
        } ?? candidates.first { cert in
            !cert.isDeleted &&
            storage.getFile(.provision, from: cert) != nil &&
            storage.getFile(.certificate, from: cert) != nil
        }
    }
}
