//
//  SigningHandler.swift
//  Feather
//
//  Created by samara on 17.04.2025.
//

import Foundation
import ZsignC
import UIKit
import OSLog

final class SigningHandler: NSObject {
	private let _fileManager = FileManager.default
	private let _uuid = UUID().uuidString
    var resultUUID: String { _uuid }
	private var _movedAppPath: URL?
	// using uuid string is the best way to find the
	// app we want to sign, it does not matter what
	// type of app it is
	private var _app: AppInfoPresentable
	private var _options: Options
	private let _uniqueWorkDir: URL
    private let isVerifiedSelfUpdate: Bool
	// the options struct is not gonna decode these so
	// we're just going to do this. If appicon is not
	// specified, we're not going to modify the app
	// icon. If the cert pair is not there, fallback
	// to adhoc signing (if the option is on, otherwise
	// throw an error
	var appIcon: UIImage?
	var appCertificate: CertificatePair?
	
	init(app: AppInfoPresentable, options: Options = OptionsManager.shared.options, isVerifiedSelfUpdate: Bool = false) {
		self._app = app
		self._options = options
        self.isVerifiedSelfUpdate = isVerifiedSelfUpdate
		self._uniqueWorkDir = XSignPrivateFiles.workDirectory(prefix: "Signing")
		super.init()
	}
	
    private var executableCandidates: [URL] = []
    private var libraries: [URL] = []
    private var priorSignatures: [URL] = []

    func copy(from appUrl: URL) throws {
        try XSignPrivateFiles.createDirectory(_uniqueWorkDir)
        let movedAppURL = _uniqueWorkDir.appendingPathComponent(appUrl.lastPathComponent)
        try XSignPrivateFiles.copyToWork(appUrl, to: movedAppURL)
        let snapshotDepth = movedAppURL.pathComponents.count
        try XSignIPAExtractor.validateTree(movedAppURL) { item in
            let relative = item.pathComponents.dropFirst(snapshotDepth)
            if item.lastPathComponent.hasSuffix("_CodeSignature") { priorSignatures.append(item) }
            if ["dylib", "framework"].contains(item.pathExtension) { libraries.append(item) }
            if ["app", "appex", "framework", "dylib"].contains(item.pathExtension.lowercased()),
               !relative.contains(where: { $0.hasPrefix(".") }) {
                executableCandidates.append(item)
            }
        }
		_movedAppPath = movedAppURL
		Logger.misc.info("[\(self._uuid)] Prepared private signing workspace")
	}
	
	func modify() async throws {
		guard let movedAppPath = _movedAppPath else {
			throw SigningFileHandlerError.appNotFound
		}
		
        let infoDictionary = try XSignAppMetadata.readInfo(at: movedAppPath.appendingPathComponent("Info.plist"))
        if _options.signingOption == .default {
            try XSignMachOEncryption.verifyBundle(at: movedAppPath, candidates: executableCandidates)
        }

        let oldIdentifier = infoDictionary["CFBundleIdentifier"] as? String
        if let identifier = try XSignAppMetadata.validated(_options.appIdentifier, field: .bundleIdentifier, original: oldIdentifier),
           let oldIdentifier {
			try await _modifyPluginIdentifiers(old: oldIdentifier, new: identifier, for: movedAppPath)
		}
        let originalName = infoDictionary["CFBundleDisplayName"] as? String ?? infoDictionary["CFBundleName"] as? String
        let newName = try XSignAppMetadata.validated(_options.appName, field: .name, original: originalName)
		
		try await _modifyDict(using: infoDictionary, with: _options, to: movedAppPath)
		
		if let icon = appIcon {
			try await _modifyDict(using: infoDictionary, for: icon, to: movedAppPath)
		}
		
		if _options.changeLanguageFilesForCustomDisplayName, let name = newName {
			try await _modifyLocalesForName(name, for: movedAppPath)
		}
		
		if !_options.removeFiles.isEmpty {
			try await _removeFiles(for: movedAppPath, from: _options.removeFiles)
		}
		
		try await _removePresetFiles(for: movedAppPath)
		try await _removeWatchIfNeeded(for: movedAppPath)
		
		if _options.experiment_supportLiquidGlass {
			try await _locateMachosAndChangeToSDK26(for: movedAppPath)
		}
		
        let didInject = _options.experiment_replaceSubstrateWithEllekit || !_options.injectionFiles.isEmpty
        if didInject {
            try await _inject(for: movedAppPath, with: _options)
        }

        let librariesForFixup = didInject ? _enumerateFiles(at: movedAppPath) {
            $0.hasSuffix(".dylib") || $0.hasSuffix(".framework")
        } : libraries.filter { _fileManager.fileExists(atPath: $0.path) }
        _fixupArm64eSlices(for: librariesForFixup)
		
		if _options.mergeEntitlements && _options.appEntitlementsFile == nil {
			try await _mergeEntitlements(for: movedAppPath, with: _options)
		}
		
		let handler = ZsignHandler(appUrl: movedAppPath, options: _options)
		try await handler.disinject()
		try await checkPolicy()
		
		if _options.signingOption == .default {
            let credentials = try await signingCredentials()
            let started = ProcessInfo.processInfo.systemUptime
            try await handler.sign(with: credentials)
            Logger.misc.info("Zsign native duration (s): \(ProcessInfo.processInfo.systemUptime - started)")
//		} else if _options.signingOption == .adhoc {
//			try await handler.adhocSign()
		} else if _options.signingOption == .onlyModify {
			//
		} else {
			throw SigningFileHandlerError.missingCertifcate
		}
		
        if let error = handler.hadError { throw error }
        try await checkPolicy()
        try await self.move()
        try await self.addToDatabase()
	}

    @MainActor
    private func signingCredentials() throws -> ZsignHandler.Credentials {
        guard let certificate = appCertificate else { throw SigningFileHandlerError.missingCertifcate }
        let storage = Storage.shared
        guard !certificate.isDeleted, !certificate.revoked, certificate.expiration.map({ $0 > Date() }) ?? false,
              let provision = storage.getFile(.provision, from: certificate),
              let key = storage.getFile(.certificate, from: certificate),
              _fileManager.isReadableFile(atPath: provision.path),
              _fileManager.isReadableFile(atPath: key.path) else {
            throw NSError(domain: "XSign.Signing", code: 401,
                          userInfo: [NSLocalizedDescriptionKey: "الشهادة غير متاحة أو منتهية أو ملغاة. اختر شهادة صالحة."])
        }
        return .init(provisionPath: provision.path, certificatePath: key.path,
                     password: try storage.signingPassword(for: certificate))
    }

    private func checkPolicy() async throws {
        if !isVerifiedSelfUpdate, let reason = await XSignRemoteManager.shared.prepareProtectedOperation() {
            throw NSError(domain: "XSign.Policy", code: 403, userInfo: [NSLocalizedDescriptionKey: reason])
        }
    }
	
	func move() async throws {
		guard let movedAppPath = _movedAppPath else {
			throw SigningFileHandlerError.appNotFound
		}
		
		var destinationURL = try await _directory()
		
		try _fileManager.createDirectoryIfNeeded(at: destinationURL)
		
		destinationURL = destinationURL.appendingPathComponent(movedAppPath.lastPathComponent)
		
		try _fileManager.moveItem(at: movedAppPath, to: destinationURL)
		Logger.misc.info("[\(self._uuid)] Saved signed app privately")
		
		try? _fileManager.removeItem(at: _uniqueWorkDir)
	}
	
	@MainActor
	func addToDatabase() async throws {
		let app = try await _directory()
		
		guard let appUrl = _fileManager.getPath(in: app, for: "app") else {
            throw NSError(domain: "XSign.Signing", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "تعذّر العثور على محتويات التطبيق الموقّع."])
		}
		
		try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
			let bundle = Bundle(url: appUrl)
			
			Storage.shared.addSigned(
				uuid: _uuid,
				source: _app.source,
				certificate: _options.signingOption != .default ? nil : appCertificate,
				appName: bundle?.name,
				appIdentifier: bundle?.bundleIdentifier,
				appVersion: bundle?.version,
				appIcon: bundle?.iconFileName
            ) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
		}
		
		Storage.shared.copySourceMetadata(
			from: _app.uuid,
			to: _uuid,
			kind: .signed
		)
	}
	
	private func _directory() async throws -> URL {
		// Documents/Feather/Signed/\(UUID)
		_fileManager.signed(_uuid)
	}
	
	func clean() async throws {
		try _fileManager.removeFileIfNeeded(at: _uniqueWorkDir)
	}
}

extension SigningHandler {
	private func _modifyDict(using infoDictionary: NSMutableDictionary, with options: Options, to app: URL) async throws {
		if options.fileSharing { infoDictionary.setObject(true, forKey: "UISupportsDocumentBrowser" as NSCopying) }
		if options.itunesFileSharing { infoDictionary.setObject(true, forKey: "UIFileSharingEnabled" as NSCopying) }
		if options.proMotion { infoDictionary.setObject(true, forKey: "CADisableMinimumFrameDurationOnPhone" as NSCopying) }
		if options.gameMode { infoDictionary.setObject(true, forKey: "GCSupportsGameMode" as NSCopying)}
		if options.ipadFullscreen { infoDictionary.setObject(true, forKey: "UIRequiresFullScreen" as NSCopying) }
		if options.removeURLScheme { infoDictionary.removeObject(forKey: "CFBundleURLTypes") }
		
		if options.appAppearance != .default {
			infoDictionary.setObject(options.appAppearance.rawValue, forKey: "UIUserInterfaceStyle" as NSCopying)
		}
		if options.minimumAppRequirement != .default {
			infoDictionary.setObject(options.minimumAppRequirement.rawValue, forKey: "MinimumOSVersion" as NSCopying)
		}
		
		if options.experiment_disableLiquidGlass { infoDictionary.setObject(true, forKey: "UIDesignRequiresCompatibility" as NSCopying) }
		if options.experiment_supportLiquidGlass { infoDictionary.setObject(false, forKey: "UIDesignRequiresCompatibility" as NSCopying) }
		
		// useless crap
		if infoDictionary["UISupportedDevices"] != nil {
			infoDictionary.removeObject(forKey: "UISupportedDevices")
		}
		
		// MARK: Prominant values
		
        try XSignAppMetadata.apply(name: options.appName, bundleIdentifier: options.appIdentifier,
            version: options.appVersion, to: infoDictionary)

		let infoData = try PropertyListSerialization.data(fromPropertyList: infoDictionary, format: .binary, options: 0)
		try infoData.write(to: app.appendingPathComponent("Info.plist"), options: .atomic)
	}
	
	private func _modifyDict(using infoDictionary: NSMutableDictionary, for image: UIImage, to app: URL) async throws {
		let imageSizes = [
            (width: 120, height: 120, name: "FRIcon60x60@2x.png"),
            (width: 180, height: 180, name: "FRIcon60x60@3x.png"),
            (width: 152, height: 152, name: "FRIcon76x76@2x~ipad.png"),
            (width: 167, height: 167, name: "FRIcon83.5x83.5@2x~ipad.png")
		]
		
		for imageSize in imageSizes {
			let resizedImage = image.resize(imageSize.width, imageSize.height)
			guard let imageData = resizedImage.pngData() else { throw CocoaError(.fileWriteUnknown) }
			let fileURL = app.appendingPathComponent(imageSize.name)
			
			try imageData.write(to: fileURL, options: .atomic)
		}
		
		let cfBundleIcons: [String: Any] = [
			"CFBundlePrimaryIcon": [
				"CFBundleIconFiles": ["FRIcon60x60"]
			]
		]
		
		let cfBundleIconsIpad: [String: Any] = [
			"CFBundlePrimaryIcon": [
				"CFBundleIconFiles": ["FRIcon60x60", "FRIcon76x76", "FRIcon83.5x83.5"]
			]
		]
		
        for key in ["CFBundleIconName", "CFBundleIconFile", "CFBundleIconFiles",
                    "CFBundleIconFiles~iphone", "CFBundleIconFiles~ipad"] {
            infoDictionary.removeObject(forKey: key)
        }
        infoDictionary["CFBundleIcons"] = cfBundleIcons
        infoDictionary["CFBundleIcons~iphone"] = cfBundleIcons
        infoDictionary["CFBundleIcons~ipad"] = cfBundleIconsIpad
		
		let infoData = try PropertyListSerialization.data(fromPropertyList: infoDictionary, format: .binary, options: 0)
		try infoData.write(to: app.appendingPathComponent("Info.plist"), options: .atomic)
	}
	
	private func _modifyLocalesForName(_ name: String, for app: URL) async throws {
		let localizationBundles = try _fileManager
			.contentsOfDirectory(at: app, includingPropertiesForKeys: nil)
			.filter { $0.pathExtension == "lproj" }
		
		for bundleURL in localizationBundles {
			let plistURL = bundleURL.appendingPathComponent("InfoPlist.strings")
			
            guard _fileManager.fileExists(atPath: plistURL.path) else { continue }
            do {
                let dictionary = try XSignAppMetadata.readInfo(at: plistURL)
                dictionary["CFBundleDisplayName"] = name
                dictionary["CFBundleName"] = name
                let locData = try PropertyListSerialization.data(fromPropertyList: dictionary, format: .binary, options: 0)
                try locData.write(to: plistURL, options: .atomic)
            } catch {
                continue
            }
		}
	}
	
	private func _modifyPluginIdentifiers(
		old oldIdentifier: String,
		new newIdentifier: String,
		for app: URL
	) async throws {
        func updatedIdentifier(_ value: String) -> String {
            if value == oldIdentifier { return newIdentifier }
            guard value.hasPrefix(oldIdentifier + ".") else { return value }
            return newIdentifier + value.dropFirst(oldIdentifier.count)
        }
        let pluginBundles = _enumerateFiles(at: app) {
			$0.hasSuffix(".app") || $0.hasSuffix(".appex")
		}
		
		for bundleURL in pluginBundles {
			let infoPlistURL = bundleURL.appendingPathComponent("Info.plist")
			
			guard let infoDict = NSDictionary(contentsOf: infoPlistURL)?.mutableCopy() as? NSMutableDictionary else {
				continue
			}
			
			var didChange = false
			
			// CFBundleIdentifier
			if let oldValue = infoDict["CFBundleIdentifier"] as? String {
				let newValue = updatedIdentifier(oldValue)
				if oldValue != newValue {
					infoDict["CFBundleIdentifier"] = newValue
					didChange = true
				}
			}
			
			// WKCompanionAppBundleIdentifier
			if let oldValue = infoDict["WKCompanionAppBundleIdentifier"] as? String {
				let newValue = updatedIdentifier(oldValue)
				if oldValue != newValue {
					infoDict["WKCompanionAppBundleIdentifier"] = newValue
					didChange = true
				}
			}
			if let extensionDict = (infoDict["NSExtension"] as? NSDictionary)?.mutableCopy() as? NSMutableDictionary {
				// NSExtension → NSExtensionAttributes → WKAppBundleIdentifier
				if
					let attributes = (extensionDict["NSExtensionAttributes"] as? NSDictionary)?.mutableCopy() as? NSMutableDictionary,
					let oldValue = attributes["WKAppBundleIdentifier"] as? String
				{
					let newValue = updatedIdentifier(oldValue)
					if oldValue != newValue {
						attributes["WKAppBundleIdentifier"] = newValue
                        extensionDict["NSExtensionAttributes"] = attributes
						didChange = true
					}
				}
                
				// NSExtension → NSExtensionFileProviderDocumentGroup
				if
					let oldValue = extensionDict["NSExtensionFileProviderDocumentGroup"] as? String
				{
					let newValue = updatedIdentifier(oldValue)
					if oldValue != newValue {
						extensionDict["NSExtensionFileProviderDocumentGroup"] = newValue
						didChange = true
					}
				}
                
				infoDict["NSExtension"] = extensionDict
			}
			
            if didChange {
                let pluginData = try PropertyListSerialization.data(fromPropertyList: infoDict, format: .binary, options: 0)
                try pluginData.write(to: infoPlistURL, options: .atomic)
            }
		}
	}
	
	private func _removePresetFiles(for app: URL) async throws {
		var files = [
			"_CodeSignature", // Fallbaccck for some reason the locate doesnt work
			"embedded.mobileprovision", // Remove this because zsign doesn't replace it
			"com.apple.WatchPlaceholder", // Useless
			"SignedByEsign" // Useless
		].map {
			app.appendingPathComponent($0)
		}
		
        files += priorSignatures
		
		for file in files {
			try _fileManager.removeFileIfNeeded(at: file)
		}
	}
	
	// horrible edge-case
	private func _removeWatchIfNeeded(for app: URL) async throws {
		let watchDir = app.appendingPathComponent("Watch")
		guard _fileManager.fileExists(atPath: watchDir.path) else { return }
		
		let contents = try _fileManager.contentsOfDirectory(at: watchDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
		
		for app in contents where app.pathExtension == "app" {
			let infoPlist = app.appendingPathComponent("Info.plist")
			if !_fileManager.fileExists(atPath: infoPlist.path) {
				try? _fileManager.removeItem(at: app)
			}
		}
	}
	
	private func _removeFiles(for app: URL, from appendingComponent: [String]) async throws {
        let filesToRemove = try appendingComponent.map { relative -> URL in
            let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
            guard !relative.contains("\\"), !relative.contains("\0"),
                  parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
                throw XSignIPAExtractor.InvalidArchive.unsafePath
            }
            return app.appendingPathComponent(relative)
        }
		
		for url in filesToRemove {
			try _fileManager.removeFileIfNeeded(at: url)
		}
	}
	
	private func _inject(for app: URL, with options: Options) async throws {
		let handler = TweakHandler(app: app, options: options)
		try await handler.getInputFiles()
	}
	
	private func _locateMachosAndChangeToSDK26(for app: URL) async throws {
		if let url = Bundle(url: app)?.executableURL {
			LCPatchMachOForSDK26(url.path)
		}
	}
	
    // Older arm64e slices need to match their fat headers on iOS 26.
    private func _fixupArm64eSlices(for machoFiles: [URL]) {
		
		for fileURL in machoFiles {
			switch fileURL.pathExtension {
			case "dylib":
				LCPatchMachOFixupARM64eSlice(fileURL.path)
			case "framework":
				if
					let bundle = Bundle(url: fileURL),
					let execURL = bundle.executableURL
				{
					LCPatchMachOFixupARM64eSlice(execURL.path)
				}
			default:
				continue
			}
		}
	}
	
	// shit ass code
	private func _mergeEntitlements(for app: URL, with options: Options) async throws {
		guard let appBinPath = Bundle(url: app)?.executableURL else {
			throw SigningFileHandlerError.appNotFound
		}
		
		guard 
			let binaryProfile = LCGetMachOEntitlements(appBinPath.path),
			let binaryEntitlementsDict = (try? PropertyListSerialization.propertyList(
				from: binaryProfile,
				options: [],
				format: nil
			)) as? [String: Any]
		else {
			return
		}
		
        let provisionURL = await MainActor.run {
            self.appCertificate.flatMap { Storage.shared.getFile(.provision, from: $0) }
        }
        guard let ourEntitlements = CertificateReader(provisionURL).decoded,
              let ourTeamIdentifier = ourEntitlements.TeamIdentifier.first else {
			return 
		}
		
		let originalIdentifier = await MainActor.run { self._app.identifier }
		let ourBundleIdentifer = options.appIdentifier ?? originalIdentifier
		
		var baseDictionary: [String: Any] = (ourEntitlements.Entitlements ?? [:]).mapValues { $0.value }
		let additionsDictionary: [String: Any] = binaryEntitlementsDict

		
		func unwrapPlistValue(_ value: Any, replacingWildcard newAppID: String?) -> Any? {
			if let anyCodable = value as? AnyCodable {
				return unwrapPlistValue(anyCodable.value, replacingWildcard: newAppID)
			} else if value is NSNull {
				return nil
			} else if let stringValue = value as? String {
				if let newAppID {
					return stringValue.replacingOccurrences(of: "*", with: newAppID)
				}
				return stringValue
			} else if let arrayValue = value as? [Any] {
				return arrayValue.compactMap { unwrapPlistValue($0, replacingWildcard: newAppID) }
			} else if let dictValue = value as? [String: Any] {
				var out: [String: Any] = [:]
				for (k, v) in dictValue {
					if let clean = unwrapPlistValue(v, replacingWildcard: newAppID) {
						out[k] = clean
					}
				}
				return out
			} else if value is Bool || value is Int || value is Int64 || value is Double || value is Float || value is Data || value is Date || value is NSNumber {
				return value
			}
			return nil
		}

		baseDictionary = baseDictionary.reduce(into: [:]) { result, entry in
			let (key, value) = entry
			let preserveWildcard = (key == "com.apple.developer.associated-domains" || key == "application-identifier")
			if let clean = unwrapPlistValue(value, replacingWildcard: preserveWildcard ? nil : ourBundleIdentifer) {
				result[key] = clean
			}
		}
		
		// this will not consider app extensions, zsign doesnt have functionality be more specific
		// with provisioning profiles, this works fine for impactors "Only register main bundle" though.
		if let keychainGroups = additionsDictionary["keychain-access-groups"] as? [Any] {
			baseDictionary["keychain-access-groups"] = keychainGroups
		}
		
		let regex = try NSRegularExpression(pattern: "^[A-Z0-9]{10}\\.")
		
		if let groups = baseDictionary["keychain-access-groups"] as? [String] {
			// remove anything that does not match XXXXXXXXXX. (for example, com.apple.token)
			// only XXXXXXXXXX.* is allowed on keychain-access-groups
			let validGroups = groups.filter { group in
				let range = NSRange(location: 0, length: group.utf16.count)
				return regex.firstMatch(in: group, options: [], range: range) != nil
			}
			
			let updatedGroups = validGroups.map { group -> String in
				let range = NSRange(location: 0, length: group.utf16.count)
				if regex.firstMatch(in: group, options: [], range: range) != nil && group.count >= 11 {
					let suffix = group.suffix(from: group.index(group.startIndex, offsetBy: 11))
					return "\(ourTeamIdentifier).\(suffix)"
				}
				return group
			}
			
			baseDictionary["keychain-access-groups"] = updatedGroups
		}
		
		guard PropertyListSerialization.propertyList(baseDictionary, isValidFor: .xml) else {
			return
		}
		let plistData = try PropertyListSerialization.data(
			fromPropertyList: baseDictionary,
			format: .xml,
			options: 0
		)

		let tempEntitlementsURL = _uniqueWorkDir
			.appendingPathComponent(UUID().uuidString)
			.appendingPathExtension("plist")
		
		try plistData.write(to: tempEntitlementsURL, options: .atomic)
		
		_options.appEntitlementsFile = tempEntitlementsURL
	}
	
	private func _enumerateFiles(at base: URL, where predicate: (String) -> Bool) -> [URL] {
		guard let fileEnum = _fileManager.enumerator(atPath: base.path) else {
			return []
		}
		
		var results: [URL] = []
		
		while let file = fileEnum.nextObject() as? String {
			if predicate(file) {
				results.append(base.appendingPathComponent(file))
			}
		}
		
		return results
	}
}

enum SigningFileHandlerError: Error, LocalizedError {
	case appNotFound
	case infoPlistNotFound
	case missingCertifcate
	case disinjectFailed
	case signFailed
    case invalidSignedIdentity
	
	var errorDescription: String? {
		switch self {
		case .appNotFound: "Unable to locate bundle path."
		case .infoPlistNotFound: "Unable to locate info.plist path."
		case .missingCertifcate: "No certificate was specified."
		case .disinjectFailed: "Removing mach-O load paths failed."
		case .signFailed: "تعذّر توقيع الحزمة. تحقق من صلاحية الشهادة وتوافقها مع التطبيق وملحقاته، ومن سلامة الملفات المضافة."
        case .invalidSignedIdentity: "التوقيع الناتج لا يطابق بندل التطبيق وفريق الشهادة. أُوقف طلب التثبيت."
		}
	}
}
