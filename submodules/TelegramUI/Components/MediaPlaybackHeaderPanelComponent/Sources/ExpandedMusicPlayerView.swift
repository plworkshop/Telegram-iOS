import UIKit
import Display
import AccountContext
import TelegramCore
import TelegramPresentationData
import TelegramUIPreferences
import SwiftSignalKit
import UniversalMediaPlayer
import PhotoResources
import UndoUI

final class ExpandedMusicPlayerView: UIView {
    let account: Account
    var controller: (() -> ViewController?)?
    private let context: AccountContext
    private let engine: TelegramEngine
    private let mediaManager: MediaManager
    private let backdrop = MusicPlayerBackdropView()
    private let artwork = TransformImageView()
    private let artworkButton = UIButton(type: .custom)
    private var artworkPreview: MusicArtworkPreviewView?
    private let title = UILabel()
    private let artist = UILabel()
    private let shareButton = UIButton(type: .system)
    private let orderButton = UIButton(type: .system)
    private let previousButton = UIButton(type: .system)
    private let playPauseButton = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)
    private let repeatButton = UIButton(type: .system)
    private let profileButton = UIButton(type: .system)
    private let scrubber: MediaPlayerScrubbingNode
    private let scrubberAccessibility = AccessibilityAreaNode()
    private let elapsedTime: MediaPlayerTimeTextNode
    private let totalTime: MediaPlayerTimeTextNode
    private let copyProtection = MetaDisposable()
    private var playbackDisposable: Disposable?
    private var savedMusicDisposable: Disposable?
    private var item: SharedMediaPlaylistItem?
    private var scrubberItem: SharedMediaPlaylistItem?
    private var file: FileMediaReference?
    private var messageId: EngineMessage.Id?
    private var canExport = false
    private var savedMusicIds: Set<Int64>?
    private var isChangingProfile = false
    private var status: MediaPlayerStatus?
    private var order: MusicPlaybackSettingsOrder = .regular
    private var looping: MusicPlaybackSettingsLooping = .none
    private var theme: PresentationTheme
    private var strings: PresentationStrings?

    init(context: AccountContext, account: Account, theme: PresentationTheme) {
        self.account = account
        self.context = context
        self.engine = account === context.account ? context.engine : TelegramEngine(account: account)
        self.mediaManager = context.sharedContext.mediaManager
        self.theme = theme
        let timeFont = UIFont.monospacedDigitSystemFont(ofSize: 12.0, weight: .medium)
        self.elapsedTime = MediaPlayerTimeTextNode(textColor: theme.list.itemSecondaryTextColor, textFont: timeFont)
        self.totalTime = MediaPlayerTimeTextNode(textColor: theme.list.itemSecondaryTextColor, textFont: timeFont)
        self.scrubber = MediaPlayerScrubbingNode(content: .standard(
            lineHeight: 3.0,
            lineCap: .round,
            scrubberHandle: .circle,
            backgroundColor: theme.list.itemPrimaryTextColor.withAlphaComponent(0.18),
            foregroundColor: theme.list.itemPrimaryTextColor,
            bufferingColor: .clear,
            chapters: []
        ))
        super.init(frame: .zero)

        self.addSubview(self.backdrop)
        self.artwork.layer.cornerRadius = 12.0
        self.artwork.clipsToBounds = true
        self.addSubview(self.artwork)
        self.artworkButton.accessibilityIdentifier = "musicPlayerArtwork"
        self.artworkButton.addTarget(self, action: #selector(self.openArtwork), for: .touchUpInside)
        self.addSubview(self.artworkButton)
        self.title.font = .systemFont(ofSize: 17.0, weight: .semibold)
        self.title.lineBreakMode = .byTruncatingMiddle
        self.artist.font = .systemFont(ofSize: 14.0)
        self.addSubview(self.title)
        self.addSubview(self.artist)
        self.shareButton.setImage(UIImage(systemName: "square.and.arrow.up", withConfiguration: UIImage.SymbolConfiguration(pointSize: 21.0, weight: .medium)), for: .normal)
        self.shareButton.addTarget(self, action: #selector(self.sharePressed), for: .touchUpInside)
        self.addSubview(self.shareButton)

        let trackSymbol = UIImage.SymbolConfiguration(pointSize: 25.0, weight: .semibold)
        self.previousButton.setImage(UIImage(systemName: "backward.fill", withConfiguration: trackSymbol), for: .normal)
        self.nextButton.setImage(UIImage(systemName: "forward.fill", withConfiguration: trackSymbol), for: .normal)
        self.orderButton.addTarget(self, action: #selector(self.orderPressed), for: .touchUpInside)
        self.previousButton.addTarget(self, action: #selector(self.previousPressed), for: .touchUpInside)
        self.playPauseButton.addTarget(self, action: #selector(self.playPausePressed), for: .touchUpInside)
        self.nextButton.addTarget(self, action: #selector(self.nextPressed), for: .touchUpInside)
        self.repeatButton.addTarget(self, action: #selector(self.repeatPressed), for: .touchUpInside)
        self.profileButton.addTarget(self, action: #selector(self.profilePressed), for: .touchUpInside)
        self.addSubview(self.scrubber.view)
        self.scrubber.view.disablesInteractiveTransitionGestureRecognizer = true
        self.scrubber.view.accessibilityElementsHidden = true
        self.scrubberAccessibility.accessibilityTraits = [.adjustable]
        self.scrubberAccessibility.increment = { [weak self] in self?.accessibilitySeek(by: 15.0) }
        self.scrubberAccessibility.decrement = { [weak self] in self?.accessibilitySeek(by: -15.0) }
        self.addSubview(self.scrubberAccessibility.view)
        self.totalTime.alignment = .right
        self.addSubview(self.elapsedTime.view)
        self.addSubview(self.totalTime.view)
        self.addSubview(self.orderButton)
        self.addSubview(self.previousButton)
        self.addSubview(self.playPauseButton)
        self.addSubview(self.nextButton)
        self.addSubview(self.repeatButton)
        self.addSubview(self.profileButton)
        self.scrubber.seek = { [weak self] position in
            self?.mediaManager.playlistControl(.seek(position), type: .music)
        }
        let playback = self.mediaManager.musicMediaPlayerState
        |> filter { value in
            if let (playingAccount, playback, type) = value, playingAccount === account, type == .music, case .loading = playback {
                return false
            }
            return true
        }
        |> map { value -> SharedMediaPlayerItemPlaybackState? in
            if let (playingAccount, playback, type) = value, playingAccount === account, type == .music, case let .state(state) = playback {
                return state
            }
            return nil
        }
        |> deliverOnMainQueue
        let status = playback
        |> map { value in
            if let status = value?.status, status.duration.isFinite, status.timestamp.isFinite {
                return status
            }
            return MediaPlayerStatus(generationTimestamp: 0.0, duration: 0.0, dimensions: .zero, timestamp: 0.0, baseRate: 1.0, seekId: 0, status: .paused, soundEnabled: true)
        }
        self.elapsedTime.status = combineLatest(status, self.scrubber.scrubbingTimestamp)
        |> map { value, scrubbingTimestamp in
            guard let scrubbingTimestamp else {
                return value
            }
            return MediaPlayerStatus(generationTimestamp: 0.0, duration: value.duration, dimensions: value.dimensions, timestamp: scrubbingTimestamp, baseRate: value.baseRate, seekId: value.seekId, status: .paused, soundEnabled: value.soundEnabled)
        }
        self.playbackDisposable = playback.startStrict(next: { [weak self] state in
            guard let self else { return }
            self.status = state?.status
            self.totalTime.defaultDuration = self.status.flatMap { $0.duration.isFinite && $0.duration > 0.0 ? $0.duration : nil }
            self.updatePlaybackControls()
            guard let state else {
                self.scrubberItem = nil
                self.scrubber.setTrackStatus(nil, trackChanged: false, animated: false)
                return
            }
            if state.status.duration.isFinite, state.status.duration > 0.0, state.status.timestamp.isFinite {
                let changed = !arePlaylistItemsEqual(self.scrubberItem, state.item)
                let animated = changed && self.scrubberItem != nil && self.window != nil && self.isUserInteractionEnabled
                    && !UIAccessibility.isReduceMotionEnabled && !self.context.sharedContext.currentPresentationData.with({ $0.reduceMotion })
                self.scrubberItem = state.item
                self.scrubber.setTrackStatus(state.status, trackChanged: changed, animated: animated)
            }
            self.order = state.order
            self.looping = state.looping
            self.updateModes()
        })
        self.savedMusicDisposable = (self.engine.peers.savedMusicIds() |> deliverOnMainQueue).startStrict(next: { [weak self] ids in
            self?.savedMusicIds = ids
            self?.updateExportButtons()
        })
        self.applyColors()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        self.artworkPreview?.removeFromSuperview()
        self.playbackDisposable?.dispose()
        self.savedMusicDisposable?.dispose()
        self.copyProtection.dispose()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if self.window == nil {
            self.artworkPreview?.dismiss(animated: false)
        }
    }

    func update(width: CGFloat, bannerHeight: CGFloat, item: SharedMediaPlaylistItem, sourceMessageId: EngineMessage.Id? = nil, theme: PresentationTheme, strings: PresentationStrings) -> CGSize {
        let themeChanged = self.theme !== theme
        if themeChanged {
            self.theme = theme
            self.applyColors()
            self.updateModes()
            self.updateExportButtons()
        }
        if self.strings !== strings {
            self.strings = strings
            self.artworkButton.accessibilityHint = strings.VoiceOver_Common_Expand
            self.shareButton.accessibilityLabel = strings.VoiceOver_MessageContextShare
            self.orderButton.accessibilityLabel = strings.VoiceOver_Media_PlaybackOrder
            self.previousButton.accessibilityLabel = strings.VoiceOver_Media_PreviousTrack
            self.nextButton.accessibilityLabel = strings.VoiceOver_Media_NextTrack
            self.repeatButton.accessibilityLabel = strings.VoiceOver_Media_Repeat
            self.scrubberAccessibility.accessibilityLabel = strings.VoiceOver_Gallery_PlaybackPosition
            self.updatePlaybackControls()
            self.updateModes()
            self.updateExportButtons()
        }

        let inset: CGFloat = 20.0
        let contentWidth = max(0.0, width - inset * 2.0)
        let artworkSize = CGSize(width: 54.0, height: 54.0)
        let artworkTop: CGFloat = 4.0
        self.backdrop.frame = CGRect(x: 0.0, y: -bannerHeight, width: width, height: min(208.0, width * 0.64))
        self.artwork.bounds = CGRect(origin: .zero, size: artworkSize)
        self.artwork.center = CGPoint(x: inset + artworkSize.width * 0.5, y: artworkTop + artworkSize.height * 0.5)
        self.artworkButton.frame = CGRect(origin: CGPoint(x: inset, y: artworkTop), size: artworkSize)
        self.shareButton.frame = CGRect(x: width - inset - 44.0, y: artworkTop + 5.0, width: 44.0, height: 44.0)
        let titleX = inset + artworkSize.width + 12.0
        let titleWidth = max(0.0, self.shareButton.frame.minX - titleX - 8.0)
        self.title.frame = CGRect(x: titleX, y: artworkTop + 5.0, width: titleWidth, height: 22.0)
        self.artist.frame = CGRect(x: titleX, y: artworkTop + 29.0, width: titleWidth, height: 19.0)
        var art: SharedMediaPlaybackAlbumArt?
        if case let .music(title, performer, albumArt, _, _) = item.displayData {
            self.title.text = title ?? strings.MediaPlayer_UnknownTrack
            self.artist.text = performer ?? strings.MediaPlayer_UnknownArtist
            art = albumArt
        } else {
            self.title.text = strings.MediaPlayer_UnknownTrack
            self.artist.text = strings.MediaPlayer_UnknownArtist
        }
        self.artworkButton.accessibilityLabel = self.title.text
        let itemChanged = !arePlaylistItemsEqual(self.item, item)
        if itemChanged {
            self.artworkPreview?.dismiss(animated: false)
            let animateArtwork = self.item != nil && self.isUserInteractionEnabled && self.window != nil && !UIAccessibility.isReduceMotionEnabled
            self.item = item
            self.configureMedia(item: item, sourceMessageId: sourceMessageId)
            self.artwork.reset()
            self.artwork.setSignal(playerAlbumArt(engine: self.engine, fileReference: self.file, albumArt: art, thumbnail: true), dispatchOnDisplayLink: false)
            self.artwork.asyncLayout()(TransformImageArguments(corners: ImageCorners(radius: 12.0), imageSize: artworkSize, boundingSize: artworkSize, intrinsicInsets: .zero))()
            if animateArtwork {
                self.artwork.transform = CGAffineTransform(scaleX: 0.91, y: 0.91)
                UIView.animate(withDuration: 0.27, delay: 0.0, usingSpringWithDamping: 0.67, initialSpringVelocity: 0.0, options: [.beginFromCurrentState, .allowUserInteraction], animations: {
                    self.artwork.transform = .identity
                })
            }
        }
        if itemChanged || themeChanged {
            self.backdrop.artwork.reset()
            let tint = theme.overallDarkAppearance ? UIColor.black.withAlphaComponent(0.35) : theme.list.plainBackgroundColor.withAlphaComponent(0.49)
            self.backdrop.artwork.setSignal(playerAlbumArt(engine: self.engine, fileReference: self.file, albumArt: art, thumbnail: false, overlayColor: tint, drawPlaceholderWhenEmpty: false), dispatchOnDisplayLink: false)
            self.backdrop.setNeedsLayout()
        }

        let scrubberY = artworkTop + artworkSize.height + 4.0
        self.scrubber.frame = CGRect(x: inset, y: scrubberY, width: contentWidth, height: 44.0)
        self.scrubberAccessibility.frame = self.scrubber.frame
        let timeY = self.scrubber.frame.maxY - 8.0
        self.elapsedTime.frame = CGRect(x: inset, y: timeY, width: contentWidth * 0.5, height: 18.0)
        self.totalTime.frame = CGRect(x: inset + contentWidth * 0.5, y: timeY, width: contentWidth * 0.5, height: 18.0)
        let controlsY = self.elapsedTime.frame.maxY + 6.0
        let buttons = [self.orderButton, self.previousButton, self.playPauseButton, self.nextButton, self.repeatButton]
        let slotWidth = contentWidth / CGFloat(buttons.count)
        let buttonWidth = min(54.0, slotWidth)
        for (index, button) in buttons.enumerated() {
            button.frame = CGRect(x: inset + (CGFloat(index) + 0.5) * slotWidth - buttonWidth * 0.5, y: controlsY, width: buttonWidth, height: 52.0)
        }
        self.profileButton.frame = CGRect(x: inset, y: controlsY + 64.0, width: contentWidth, height: 48.0)
        return CGSize(width: width, height: self.profileButton.frame.maxY + 16.0)
    }

    func setContentsVisible(_ visible: Bool, animated: Bool, completion: ((Bool) -> Void)? = nil) {
        if !visible {
            self.artworkPreview?.dismiss(animated: false)
        }
        self.backdrop.setExpanded(visible, animated: animated, completion: animated ? completion : nil)
        // Let the glass reach each row before making it legible. On collapse the controls clear the moving edge first.
        let stages: [(views: [UIView], delay: TimeInterval, reveal: TimeInterval, dismiss: TimeInterval)] = [
            ([self.artwork, self.artworkButton, self.title, self.artist, self.shareButton], 0.08, 0.26, 0.12),
            ([self.scrubber.view, self.elapsedTime.view, self.totalTime.view], 0.11, 0.21, 0.09),
            ([self.orderButton, self.previousButton, self.playPauseButton, self.nextButton, self.repeatButton], 0.15, 0.22, 0.07),
            ([self.profileButton], 0.19, 0.20, 0.05)
        ]
        for (index, stage) in stages.enumerated() {
            let changes = {
                for view in stage.views {
                    view.alpha = visible ? 1.0 : 0.0
                }
                if index == 0 {
                    self.artwork.transform = visible ? .identity : CGAffineTransform(translationX: 0.0, y: -8.0).scaledBy(x: 0.92, y: 0.92)
                }
            }
            if animated && visible && index == 0 {
                UIView.animate(withDuration: stage.reveal, delay: stage.delay, usingSpringWithDamping: 0.76, initialSpringVelocity: 0.0, options: [.beginFromCurrentState, .allowUserInteraction], animations: changes)
            } else if animated {
                UIView.animate(withDuration: visible ? stage.reveal : stage.dismiss, delay: visible ? stage.delay : 0.0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut], animations: changes)
            } else {
                for view in stage.views {
                    view.layer.removeAllAnimations()
                }
                changes()
            }
        }
        if !animated {
            completion?(true)
        }
    }

    @objc private func openArtwork() {
        guard self.isUserInteractionEnabled, self.artworkPreview == nil, let window = self.window, let strings = self.strings,
              case let .music(_, _, albumArt, _, _)? = self.item?.displayData else {
            return
        }
        let reduceMotion = UIAccessibility.isReduceMotionEnabled || self.context.sharedContext.currentPresentationData.with { $0.reduceMotion }
        let preview = MusicArtworkPreviewView(frame: window.bounds, source: self.artwork, title: self.title.text, closeTitle: strings.Common_Close, reduceMotion: reduceMotion)
        preview.cover.captureProtected = self.artwork.captureProtected
        preview.cover.layer.contents = self.artwork.image?.cgImage
        preview.onDismissed = { [weak self] in
            self?.artworkPreview = nil
            if let self, self.window != nil, self.isUserInteractionEnabled {
                UIAccessibility.post(notification: .layoutChanged, argument: self.artworkButton)
            }
        }
        self.artworkPreview = preview
        window.addSubview(preview)
        preview.show()
        let size = preview.cover.bounds.size
        preview.cover.setSignal(playerAlbumArt(engine: self.engine, fileReference: self.file, albumArt: albumArt, thumbnail: false, drawPlaceholderWhenEmpty: false), dispatchOnDisplayLink: false)
        preview.cover.asyncLayout()(TransformImageArguments(corners: ImageCorners(radius: 0.0), imageSize: size, boundingSize: size, intrinsicInsets: .zero))()
    }

    private func applyColors() {
        let color = self.theme.list.itemPrimaryTextColor
        self.backdrop.updateArtworkFade(dark: self.theme.overallDarkAppearance)
        self.artwork.backgroundColor = color.withAlphaComponent(0.08)
        self.title.textColor = color
        self.artist.textColor = self.theme.list.itemSecondaryTextColor
        self.shareButton.tintColor = color
        self.previousButton.tintColor = color
        self.playPauseButton.tintColor = color
        self.nextButton.tintColor = color
        self.elapsedTime.textColor = self.theme.list.itemSecondaryTextColor
        self.totalTime.textColor = self.theme.list.itemSecondaryTextColor
        let progressColor = self.theme.overallDarkAppearance ? color : self.theme.list.itemAccentColor
        self.scrubber.updateColors(backgroundColor: color.withAlphaComponent(0.18), foregroundColor: progressColor)
    }

    private func configureMedia(item: SharedMediaPlaylistItem, sourceMessageId: EngineMessage.Id?) {
        self.copyProtection.set(nil)
        self.canExport = false
        self.file = nil
        self.messageId = (item.id as? PeerMessagesMediaPlaylistItemId)?.messageId ?? sourceMessageId
        self.artwork.captureProtected = false
        self.backdrop.artwork.captureProtected = false
        defer { self.updateExportButtons() }

        guard case let .telegramFile(file, isCopyProtected, isViewOnce) = item.playbackData?.source else {
            return
        }
        self.file = file
        var isSecret = false
        if case let .message(reference, _) = file {
            self.messageId = self.messageId ?? reference.id
            isSecret = reference.isSecret == true
        }
        self.artwork.captureProtected = isCopyProtected || isViewOnce || isSecret || self.messageId?.peerId.namespace == Namespaces.Peer.SecretChat
        self.backdrop.artwork.captureProtected = self.artwork.captureProtected
        guard !self.artwork.captureProtected else {
            return
        }
        guard let peerId = self.messageId?.peerId else {
            self.canExport = true
            return
        }
        let protection: Signal<Bool, NoError>
        if peerId.namespace == Namespaces.Peer.CloudUser {
            protection = self.engine.data.subscribe(TelegramEngine.EngineData.Item.Peer.CopyProtectionEnabled(id: peerId), TelegramEngine.EngineData.Item.Peer.MyCopyProtectionEnabled(id: peerId))
            |> map { peerProtected, accountProtected in peerProtected || accountProtected }
        } else {
            protection = self.engine.data.subscribe(TelegramEngine.EngineData.Item.Peer.CopyProtectionEnabled(id: peerId))
        }
        self.copyProtection.set((protection |> deliverOnMainQueue).startStrict(next: { [weak self] isProtected in
            self?.canExport = !isProtected
            self?.artwork.captureProtected = isProtected
            self?.backdrop.artwork.captureProtected = isProtected
            self?.artworkPreview?.cover.captureProtected = isProtected
            self?.updateExportButtons()
        }))
    }

    private func updateExportButtons() {
        self.shareButton.isEnabled = self.canExport
        guard let strings = self.strings else { return }
        let saved = self.file.flatMap { self.savedMusicIds?.contains($0.media.fileId.id) }
        var configuration: UIButton.Configuration
        if #available(iOS 26.0, *) {
            configuration = saved == true ? .glass() : .prominentGlass()
        } else {
            configuration = .filled()
        }
        configuration.cornerStyle = .capsule
        configuration.baseBackgroundColor = saved == true ? self.theme.list.controlSecondaryColor : self.theme.list.itemCheckColors.fillColor
        configuration.baseForegroundColor = saved == true ? self.theme.list.itemPrimaryTextColor : self.theme.list.itemCheckColors.foregroundColor
        configuration.title = saved == true ? strings.MediaPlayer_SavedMusic_RemoveFromProfileShort : strings.MediaPlayer_SavedMusic_AddToProfile
        configuration.image = saved == true ? nil : UIImage(systemName: "music.note")
        configuration.imagePadding = 8.0
        self.profileButton.configuration = configuration
        self.profileButton.isEnabled = self.canExport && saved != nil && !self.isChangingProfile
    }

    private func updateModes() {
        guard let strings = self.strings else { return }
        let symbol = UIImage.SymbolConfiguration(pointSize: 19.0, weight: .medium)
        self.orderButton.setImage(UIImage(systemName: self.order == .random ? "shuffle" : "arrow.up.arrow.down", withConfiguration: symbol), for: .normal)
        self.orderButton.tintColor = self.order == .regular ? self.theme.list.itemSecondaryTextColor : self.theme.list.itemAccentColor
        switch self.order {
        case .regular: self.orderButton.accessibilityValue = strings.VoiceOver_Media_PlaybackOrderRegular
        case .reversed: self.orderButton.accessibilityValue = strings.VoiceOver_Media_PlaybackOrderReversed
        case .random: self.orderButton.accessibilityValue = strings.VoiceOver_Media_PlaybackOrderShuffle
        }
        self.repeatButton.setImage(UIImage(systemName: self.looping == .item ? "repeat.1" : "repeat", withConfiguration: symbol), for: .normal)
        self.repeatButton.tintColor = self.looping == .none ? self.theme.list.itemSecondaryTextColor : self.theme.list.itemAccentColor
        switch self.looping {
        case .none: self.repeatButton.accessibilityValue = strings.VoiceOver_Common_Off
        case .item: self.repeatButton.accessibilityValue = strings.VoiceOver_Media_RepeatOne
        case .all: self.repeatButton.accessibilityValue = strings.VoiceOver_Media_RepeatAll
        }
    }

    @objc private func orderPressed() {
        switch self.order {
        case .regular: self.order = .reversed
        case .reversed: self.order = .random
        case .random: self.order = .regular
        }
        let order = self.order
        let _ = updateMusicPlaybackSettingsInteractively(accountManager: self.context.sharedContext.accountManager, { $0.withUpdatedOrder(order) }).startStandalone()
        self.mediaManager.playlistControl(.setOrder(order), type: .music)
        self.updateModes()
    }

    @objc private func repeatPressed() {
        switch self.looping {
        case .none: self.looping = .item
        case .item: self.looping = .all
        case .all: self.looping = .none
        }
        let looping = self.looping
        let _ = updateMusicPlaybackSettingsInteractively(accountManager: self.context.sharedContext.accountManager, { $0.withUpdatedLooping(looping) }).startStandalone()
        self.mediaManager.playlistControl(.setLooping(looping), type: .music)
        self.updateModes()
    }

    @objc private func sharePressed() {
        guard self.canExport, let file = self.file else { return }
        if let messageId = self.messageId, messageId.namespace == Namespaces.Message.Cloud {
            let _ = (self.engine.data.get(TelegramEngine.EngineData.Item.Messages.Message(id: messageId)) |> deliverOnMainQueue).startStandalone(next: { [weak self] message in
                guard let self, self.canExport, self.isUserInteractionEnabled, self.messageId == messageId, let message else { return }
                self.presentShare(.messages([message._asMessage()]))
            })
        } else {
            self.presentShare(.media(file.abstract, nil))
        }
    }

    private func presentShare(_ subject: ShareControllerSubject) {
        guard let controller = self.controller?() else { return }
        let shareContext = self.account === self.context.account ? self.context : self.context.sharedContext.makeTempAccountContext(account: self.account)
        controller.present(self.context.sharedContext.makeShareScreen(context: shareContext, params: ShareControllerParams(subject: subject)), in: .window(.root))
    }

    @objc private func profilePressed() {
        guard self.canExport, !self.isChangingProfile, let file = self.file, let ids = self.savedMusicIds else { return }
        let wasSaved = ids.contains(file.media.fileId.id)
        let action = wasSaved ? (self.engine.peers.removeSavedMusic(file: file) |> castError(AddSavedMusicError.self)) : self.engine.peers.addSavedMusic(file: file)
        self.isChangingProfile = true
        self.updateExportButtons()
        let _ = (action |> deliverOnMainQueue).startStandalone(error: { [weak self] _ in
            self?.completeProfileAction(wasSaved: wasSaved, failed: true)
        }, completed: { [weak self] in
            self?.completeProfileAction(wasSaved: wasSaved, failed: false)
        })
    }

    private func completeProfileAction(wasSaved: Bool, failed: Bool) {
        self.isChangingProfile = false
        self.updateExportButtons()
        guard let controller = self.controller?() else { return }
        let presentation = self.context.sharedContext.currentPresentationData.with { $0 }
        let text = failed ? presentation.strings.Login_UnknownError : (wasSaved ? presentation.strings.MediaPlayer_SavedMusic_RemovedFromProfile : presentation.strings.MediaPlayer_SavedMusic_AddedToProfile)
        controller.present(UndoOverlayController(presentationData: presentation, content: .info(title: nil, text: text, timeout: 3.0, customUndoText: nil), elevatedLayout: false, animateInAsReplacement: false, action: { _ in true }), in: .current)
    }

    var isPlaying: Bool {
        switch self.status?.status {
        case .playing:
            return true
        case let .buffering(_, whilePlaying, _, _):
            return whilePlaying
        case .paused, nil:
            return false
        }
    }

    private func updatePlaybackControls() {
        let isPlaying = self.isPlaying
        let symbol = UIImage.SymbolConfiguration(pointSize: 32.0, weight: .semibold)
        self.playPauseButton.setImage(UIImage(systemName: isPlaying ? "pause.fill" : "play.fill", withConfiguration: symbol), for: .normal)
        self.playPauseButton.accessibilityLabel = isPlaying ? self.strings?.VoiceOver_Media_PlaybackPause : self.strings?.VoiceOver_Media_PlaybackPlay
        guard let status = self.status, status.duration.isFinite, status.duration > 0.0 else {
            self.scrubber.enableScrubbing = false
            self.scrubberAccessibility.accessibilityElementsHidden = true
            return
        }
        self.scrubber.enableScrubbing = true
        self.scrubberAccessibility.accessibilityElementsHidden = false
        let progress = min(1.0, max(0.0, status.timestamp / status.duration))
        self.scrubberAccessibility.accessibilityValue = NumberFormatter.localizedString(from: NSNumber(value: progress), number: .percent)
    }

    private func accessibilitySeek(by offset: Double) {
        guard let status = self.status, status.duration.isFinite, status.duration > 0.0 else {
            return
        }
        var position = status.timestamp
        if case .playing = status.status, status.generationTimestamp > 0.0 {
            position += (CACurrentMediaTime() - status.generationTimestamp) * status.baseRate
        }
        self.mediaManager.playlistControl(.seek(min(status.duration, max(0.0, position + offset))), type: .music)
    }

    @objc private func previousPressed() {
        self.mediaManager.playlistControl(.previous, type: .music)
    }

    @objc private func playPausePressed() {
        self.mediaManager.playlistControl(.playback(.togglePlayPause), type: .music)
    }

    @objc private func nextPressed() {
        self.mediaManager.playlistControl(.next, type: .music)
    }
}

private final class MusicArtworkPreviewView: UIView {
    let cover = TransformImageView()
    var onDismissed: (() -> Void)?
    private let scrim = UIButton(type: .custom)
    private let card = UIView()
    private let closeButton = UIButton(type: .system)
    private weak var source: UIView?
    private let reduceMotion: Bool
    private var settled = false
    private var closing = false

    init(frame: CGRect, source: UIView, title: String?, closeTitle: String, reduceMotion: Bool) {
        self.source = source
        self.reduceMotion = reduceMotion
        super.init(frame: frame)
        self.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.accessibilityIdentifier = "musicPlayerArtworkPreview"
        self.accessibilityViewIsModal = true

        self.scrim.backgroundColor = UIColor.black.withAlphaComponent(0.72)
        self.scrim.alpha = 0.0
        self.scrim.isAccessibilityElement = false
        self.scrim.addTarget(self, action: #selector(self.close), for: .touchUpInside)
        self.addSubview(self.scrim)

        self.cover.clipsToBounds = true
        self.cover.layer.cornerCurve = .continuous
        self.cover.contentMode = .scaleAspectFill
        self.cover.backgroundColor = UIColor(white: 0.16, alpha: 1.0)
        self.cover.isUserInteractionEnabled = false
        self.cover.isAccessibilityElement = true
        self.cover.accessibilityTraits = .image
        self.cover.accessibilityLabel = title
        self.card.isUserInteractionEnabled = false
        self.card.addSubview(self.cover)
        self.addSubview(self.card)

        self.closeButton.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16.0, weight: .semibold)), for: .normal)
        self.closeButton.tintColor = .white
        self.closeButton.backgroundColor = UIColor(white: 0.24, alpha: 0.92)
        self.closeButton.layer.cornerRadius = 22.0
        self.closeButton.alpha = 0.0
        self.closeButton.accessibilityLabel = closeTitle
        self.closeButton.accessibilityIdentifier = "musicPlayerArtworkClose"
        self.closeButton.addTarget(self, action: #selector(self.close), for: .touchUpInside)
        self.addSubview(self.closeButton)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var destination: CGRect {
        let safe = self.bounds.inset(by: self.safeAreaInsets)
        let side = max(1.0, min(440.0, safe.width - 48.0, safe.height - 126.0))
        return CGRect(x: safe.midX - side * 0.5, y: safe.midY - side * 0.5 + 12.0, width: side, height: side)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        self.scrim.frame = self.bounds
        let destination = self.destination
        self.closeButton.frame = CGRect(x: destination.maxX - 44.0, y: destination.minY - 54.0, width: 44.0, height: 44.0)
        if self.settled && !self.closing {
            self.placeCover(in: destination, radius: 23.0)
        }
    }

    override func accessibilityPerformEscape() -> Bool {
        self.close()
        return true
    }

    func show() {
        self.layoutIfNeeded()
        let destination = self.destination
        self.card.bounds = CGRect(origin: .zero, size: destination.size)
        self.cover.frame = self.card.bounds
        let start = self.source.map { $0.convert($0.bounds, to: self) } ?? destination
        if self.reduceMotion {
            self.placeCover(in: destination, radius: 23.0)
            self.scrim.alpha = 1.0
            self.closeButton.alpha = 1.0
            self.finishOpening()
            return
        }
        self.placeCover(in: start, radius: 12.0)
        let duration = 0.56
        self.animateTurn(opening: true, duration: duration)
        UIView.animate(withDuration: 0.32, delay: 0.0, options: [.curveEaseInOut, .allowUserInteraction], animations: {
            self.scrim.alpha = 1.0
        })
        UIView.animate(withDuration: 0.20, delay: 0.20, options: [.curveEaseOut, .allowUserInteraction], animations: {
            self.closeButton.alpha = 1.0
        })
        UIView.animate(withDuration: duration, delay: 0.0, usingSpringWithDamping: 0.71, initialSpringVelocity: 0.0, options: [.allowUserInteraction, .beginFromCurrentState], animations: {
            self.placeCover(in: self.destination, radius: 23.0)
        }, completion: { finished in
            if finished && !self.closing { self.finishOpening() }
        })
    }

    @objc private func close() {
        self.dismiss(animated: !self.reduceMotion)
    }

    func dismiss(animated: Bool) {
        if !animated {
            self.closing = true
            self.finishClosing()
            return
        }
        guard !self.closing else { return }
        self.closing = true
        let end = self.source.map { $0.convert($0.bounds, to: self) } ?? self.destination
        let duration = self.settled ? 0.39 : 0.33
        self.animateTurn(opening: false, duration: duration)
        UIView.animate(withDuration: 0.27, delay: 0.0, options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction], animations: {
            self.scrim.alpha = 0.0
            self.closeButton.alpha = 0.0
        })
        UIView.animate(withDuration: duration, delay: 0.0, usingSpringWithDamping: 0.84, initialSpringVelocity: 0.0, options: [.beginFromCurrentState, .allowUserInteraction], animations: {
            self.placeCover(in: end, radius: 12.0)
        }, completion: { _ in
            self.finishClosing()
        })
    }

    private func placeCover(in frame: CGRect, radius: CGFloat) {
        let scale = max(0.01, frame.width / max(1.0, self.card.bounds.width))
        self.card.center = CGPoint(x: frame.midX, y: frame.midY)
        self.card.transform = CGAffineTransform(scaleX: scale, y: scale)
        self.cover.layer.cornerRadius = radius / scale
    }

    private func animateTurn(opening: Bool, duration: TimeInterval) {
        func tilt(yaw: CGFloat, pitch: CGFloat, roll: CGFloat) -> CATransform3D {
            var transform = CATransform3DIdentity
            transform.m34 = -1.0 / 720.0
            transform = CATransform3DRotate(transform, yaw, 0.0, 1.0, 0.0)
            transform = CATransform3DRotate(transform, pitch, 1.0, 0.0, 0.0)
            return CATransform3DRotate(transform, roll, 0.0, 0.0, 1.0)
        }

        // Keep the card's 2D spring independent of perspective, including on a quick reversal.
        let layer = self.cover.layer
        let current = layer.presentation()?.transform ?? CATransform3DIdentity
        let turn = CAKeyframeAnimation(keyPath: "transform")
        turn.values = [
            NSValue(caTransform3D: current),
            NSValue(caTransform3D: opening ? tilt(yaw: -0.39, pitch: 0.14, roll: -0.085) : tilt(yaw: 0.29, pitch: -0.10, roll: 0.065)),
            NSValue(caTransform3D: opening ? tilt(yaw: 0.056, pitch: -0.025, roll: 0.012) : tilt(yaw: 0.06, pitch: 0.0, roll: 0.012)),
            NSValue(caTransform3D: CATransform3DIdentity)
        ]
        turn.keyTimes = [0.0, opening ? 0.30 : 0.35, 0.72, 1.0]
        turn.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: 3)
        turn.duration = duration
        layer.add(turn, forKey: "artworkPerspective")
    }

    private func finishOpening() {
        self.settled = true
        self.setNeedsLayout()
        UIAccessibility.post(notification: .screenChanged, argument: self.closeButton)
    }

    private func finishClosing() {
        self.removeFromSuperview()
        let dismissed = self.onDismissed
        self.onDismissed = nil
        dismissed?()
    }
}

final class MusicPlayerOutsideTapGesture: UITapGestureRecognizer, UIGestureRecognizerDelegate {
    weak var headerView: UIView?
    var dismiss: (() -> Void)?

    init() {
        super.init(target: nil, action: nil)
        self.addTarget(self, action: #selector(self.tapped))
        self.delegate = self
        self.cancelsTouchesInView = false
        self.delaysTouchesBegan = false
        self.delaysTouchesEnded = false
    }

    private func isOutside(at point: CGPoint) -> Bool {
        guard let view = self.view, let headerView = self.headerView, let window = view.window, headerView.window === window else {
            return false
        }
        return !headerView.bounds.contains(headerView.convert(point, from: view))
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        return self.isOutside(at: touch.location(in: self.view))
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        return true
    }

    @objc private func tapped() {
        self.dismissIfOutside(at: self.location(in: self.view))
    }

    func dismissIfOutside(at point: CGPoint) {
        if self.isEnabled, self.isOutside(at: point) {
            self.dismiss?()
        }
    }
}

private final class MusicPlayerBackdropView: UIView {
    let artwork = TransformImageView()
    private let artworkContainer = UIView()
    private let artworkFade = CAGradientLayer()
    private let light = CAGradientLayer()
    private let fibers = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.isUserInteractionEnabled = false
        self.accessibilityElementsHidden = true
        self.clipsToBounds = true
        self.artwork.contentMode = .scaleAspectFill
        self.artworkContainer.alpha = 0.0
        self.artworkContainer.layer.mask = self.artworkFade
        self.artworkContainer.addSubview(self.artwork)
        self.addSubview(self.artworkContainer)

        self.light.colors = [
            UIColor.clear.cgColor,
            UIColor(red: 0.90, green: 0.91, blue: 1.0, alpha: 0.72).cgColor,
            UIColor.white.withAlphaComponent(0.96).cgColor,
            UIColor(red: 0.85, green: 0.96, blue: 1.0, alpha: 0.63).cgColor,
            UIColor.clear.cgColor
        ]
        self.light.locations = [0.04, 0.32, 0.51, 0.68, 0.96]
        self.light.startPoint = CGPoint(x: 0.0, y: 0.28)
        self.light.endPoint = CGPoint(x: 1.0, y: 0.64)
        self.light.opacity = 0.0
        self.fibers.fillColor = nil
        self.fibers.strokeColor = UIColor.white.cgColor
        self.fibers.lineWidth = 0.85
        self.fibers.shadowColor = UIColor.white.cgColor
        self.fibers.shadowOpacity = 0.75
        self.fibers.shadowRadius = 5.0
        self.fibers.shadowOffset = .zero
        self.light.mask = self.fibers
        self.layer.addSublayer(self.light)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateArtworkFade(dark: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if dark {
            self.artworkFade.colors = [UIColor.black.cgColor, UIColor.black.withAlphaComponent(0.82).cgColor, UIColor.black.withAlphaComponent(0.36).cgColor, UIColor.clear.cgColor]
            self.artworkFade.locations = [0.0, 0.35, 0.70, 1.0]
        } else {
            self.artworkFade.colors = [UIColor.black.cgColor, UIColor.black.withAlphaComponent(0.86).cgColor, UIColor.black.withAlphaComponent(0.30).cgColor, UIColor.clear.cgColor]
            self.artworkFade.locations = [0.0, 0.20, 0.44, 0.86]
        }
        CATransaction.commit()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = self.bounds.size
        guard size.width > 0.0, size.height > 0.0 else { return }
        self.artworkContainer.frame = self.bounds
        let imageSize = CGSize(width: size.width, height: size.width)
        self.artwork.frame = CGRect(origin: CGPoint(x: 0.0, y: -min(24.0, size.width * 0.06)), size: imageSize)
        self.artwork.asyncLayout()(TransformImageArguments(corners: ImageCorners(radius: 0.0), imageSize: imageSize, boundingSize: imageSize, intrinsicInsets: .zero))()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.artworkFade.frame = self.bounds
        self.light.frame = self.bounds
        self.fibers.frame = self.bounds
        let path = CGMutablePath()
        for index in 0 ..< 11 {
            let offset = CGFloat(index) * 3.2
            path.move(to: CGPoint(x: -10.0, y: size.height * 0.60 + offset))
            path.addCurve(to: CGPoint(x: size.width + 10.0, y: size.height * 0.10 + offset), control1: CGPoint(x: size.width * 0.33, y: size.height * 0.67 - offset), control2: CGPoint(x: size.width * 0.56, y: -size.height * 0.18 + offset))
        }
        self.fibers.path = path
        CATransaction.commit()
    }

    func setExpanded(_ expanded: Bool, animated: Bool, completion: ((Bool) -> Void)?) {
        let previousLight = self.light.presentation()?.opacity ?? 0.0
        self.light.removeAnimation(forKey: "disclosure")
        guard animated else {
            self.artworkContainer.layer.removeAllAnimations()
            self.artworkContainer.alpha = expanded ? 1.0 : 0.0
            return
        }

        let duration = expanded ? 0.36 : 0.21
        UIView.animate(withDuration: expanded ? 0.30 : duration, delay: 0.0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseInOut], animations: {
            self.artworkContainer.alpha = expanded ? 1.0 : 0.0
        }, completion: completion)

        let opacity = CAKeyframeAnimation(keyPath: "opacity")
        opacity.values = [previousLight, expanded ? 0.85 : 0.46, 0.30, 0.0]
        opacity.keyTimes = [0.0, 0.24, 0.58, 1.0]
        opacity.duration = duration
        let sweep = CABasicAnimation(keyPath: "transform.translation.x")
        let width = self.bounds.width
        sweep.fromValue = expanded ? -width * 0.28 : width * 0.12
        sweep.toValue = expanded ? width * 0.32 : -width * 0.32
        sweep.duration = duration
        let animation = CAAnimationGroup()
        animation.animations = [opacity, sweep]
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        self.light.add(animation, forKey: "disclosure")
    }
}
