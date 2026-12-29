import UIKit

final class TvPageController: PageController, PressWatcher {
  private static let holdSeconds = 1.0

  private let topShelf = TopShelfChannel()
  private lazy var events = TvEvents(owner: self)
  private var connected = false
  private var holdingPlayPause: Timer?

  override var channels: [Channel] {
    // TvEvents must see page logs before the generic Reports channel consumes them.
    [events] + super.channels + [HomeScreen(), topShelf]
  }

  override func viewDidLoad() {
    // The page can say hello as soon as it starts, so install the remote hooks first.
    setUpInput()
    super.viewDidLoad()
    let hold = UILongPressGestureRecognizer(target: self, action: #selector(playPauseHeld))
    hold.allowedPressTypes = [NSNumber(value: UIPress.PressType.playPause.rawValue)]
    hold.minimumPressDuration = Self.holdSeconds
    hold.delaysTouchesBegan = true
    view.addGestureRecognizer(hold)
  }

  func reset() {
    restart { [engine, topShelf] in
      AppData.clear()
      topShelf.clear()
      engine.restart()
    }
  }

  override func restart(isSafe: Bool = false, between: @escaping () -> Void = {}) {
    connected = false
    closeSearchScreen()
    super.restart(isSafe: isSafe, between: between)
  }

  override func appLeft() {
    super.appLeft()
    input.interrupt()
    input.forgetPresses()
    releasePagePresses()
    holdingPlayPause?.invalidate()
    holdingPlayPause = nil
  }

  override func appReturned() {
    super.appReturned()
    focusPage()
    TopShelf.appWillEnterForeground()
  }

  @objc private func playPauseHeld(_ hold: UILongPressGestureRecognizer) {
    if hold.state == .began { showAppMenu() }
  }

  private func showAppMenu() {
    guard presentedViewController == nil else { return }
    present(AppMenu.controller(for: self), animated: true)
  }

  private func leaveApp() {
    // UIKit has no public way back to the home screen.
    UIApplication.shared.perform(NSSelectorFromString("suspend"))
  }

  private func sendToPage(_ message: Message) {
    page.send(Json.write(message))
  }

  private func callTV(_ call: String) {
    let script = "window.__aioTV&&window.__aioTV.\(call)"
    page.send(Json.write(["__aioEval": script]))
  }

  private func jsString(_ text: String) -> String {
    let encoded = Json.write([text])
    return String(encoded.dropFirst().dropLast())
  }

  /// Native events which Viren's shared channels do not own. Other messages continue to their channels.
  func receiveTV(_ type: String, _ message: Message) -> Bool {
    switch type {
    case "hello":
      connected = true
      closeSearchScreen()
      focusPage()
    case "tvos-repeated":
      repeatInFlight = false
    case "tvos-page-color":
      view.backgroundColor = message.text("color").flatMap(Self.pageColor) ?? .black
    case "tvos-search-screen":
      searchScreenMessage(message)
    case "tvos-search-owner":
      switch message.text("owner") {
      case "results", "tabs", "menu": searchToPage(covered: false, up: searchUp(message))
      case "sidebar", "cover": searchToPage(covered: true, up: searchUp(message))
      default:
        if let value = message.text("value") { setSearchText(value) }
        searchToKeys()
      }
    case "tvos-search-scroll":
      if let owner = searchOwner { searchOwner = (owner.covered, searchUp(message)) }
      if !searchKeysActive { searchScreen?.scrollKeys(up: searchUp(message)) }
    case "tvos-keyboard":
      showListKeyboard(message)
    case "tvos-language":
      if let language = message.text("language"), !language.isEmpty { TopShelf.language(language) }
    case "log":
      let line = String((message.text("message") ?? "").prefix(400))
      if line.contains("[top-shelf]") { EngineLogBook.note(line) }
      else { AppLog.write("[page] \(message.text("level") ?? "info"): \(line)") }
    case "tvos-open-link":
      if let text = message.text("url"), let url = URL(string: text) { UIApplication.shared.open(url) }
    case "player-engine":
      // The page asks for its engine choice; this app has only AetherEngine. As with Wizaard's
      // ExoPlayer-style page, report that engine so the page does not offer mpv-only controls.
      sendToPage(["type": "player-engine", "name": "exoplayer"])
    case "fullscreen":
      // tvOS has no web fullscreen API; Wizaard reports the app's native full-screen state instead.
      sendToPage(["type": "fullscreen", "value": true])
    case "levels":
      // There are no phone-style brightness or volume controls on the Apple TV.
      sendToPage(["type": "levels", "volume": 1.0, "brightness": 1.0])
    case "voice-search":
      sendToPage(["type": "voice-result", "text": Json.null, "error": "failed"])
    case "tvos-storage-handed-over", "tvos-update-notice":
      break
    default:
      return false
    }
    return true
  }

    override var preferredFocusEnvironments: [UIFocusEnvironment] {
        if let searchScreen {
            if searchKeysActive { return [searchScreen.controller] }
            return [searchHold]
        }
        if isStarted { return [page] }
        return super.preferredFocusEnvironments
    }

    private func focusPage() {
        setNeedsFocusUpdate()
        updateFocusIfNeeded()
    }

    /**
     * Cancels tvOS's safe area for the whole screen: the page lays out edge to
     * edge and keeps its own margins, as on Android TV.
     */
    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        let safe = view.safeAreaInsets
        let added = additionalSafeAreaInsets
        let cancel = UIEdgeInsets(
            top: -(safe.top - added.top), left: -(safe.left - added.left),
            bottom: -(safe.bottom - added.bottom), right: -(safe.right - added.right)
        )
        if added != cancel { additionalSafeAreaInsets = cancel }
        restoreSafeArea()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        placeSearchScreen()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        focusPage()
    }

    // MARK: Remote

    /*
     * The presses that reach the app past the renderer's view. Menu goes to the page as Back, or leaves the
     * app before the page has said hello; Play/Pause held opens the app menu; an arrow the window didn't take
     * for the page (`steers`) goes on to tvOS's focus; the rest go to the page as keys.
     */
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard isStarted, !isCovered else { return super.pressesBegan(presses, with: event) }
        var rest = Set<UIPress>()
        for press in presses {
            pagePresses[press.type] = press
            switch press.type {
            case .menu:
                continue
            case .upArrow, .downArrow, .leftArrow, .rightArrow:
                rest.insert(press)
            case .playPause:
                holdingPlayPause?.invalidate()
                holdingPlayPause = Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.holdingPlayPause = nil
                        self?.showAppMenu()
                    }
                }
                if !page.take(press, isDown: true) { rest.insert(press) }
            default:
                if !page.take(press, isDown: true) { rest.insert(press) }
            }
        }
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard isStarted else { return super.pressesEnded(presses, with: event) }
        var rest = Set<UIPress>()
        for press in presses {
            // One that began on a keyboard or a menu over the page ends there too, even with that gone by now.
            guard pagePresses.removeValue(forKey: press.type) != nil else {
                rest.insert(press)
                continue
            }
            switch press.type {
            case .menu:
                // Back in the Search page's results or sidebar: back to its keys. The page says so (RendererBridge).
                if searchScreen != nil, !searchKeysActive {
                    callTV("searchToKeys()")
                } else if connected {
                    sendToPage(["type": "back"])
                } else {
                    leaveApp()
                }
            case .upArrow, .downArrow, .leftArrow, .rightArrow:
                rest.insert(press)
            case .playPause:
                holdingPlayPause?.invalidate()
                holdingPlayPause = nil
                if !page.take(press, isDown: false) { rest.insert(press) }
            default:
                if !page.take(press, isDown: false) { rest.insert(press) }
            }
        }
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard isStarted else { return super.pressesCancelled(presses, with: event) }
        holdingPlayPause?.invalidate()
        holdingPlayPause = nil
        for press in presses where pagePresses.removeValue(forKey: press.type) != nil && press.type != .menu {
            _ = page.take(press, isDown: false)
        }
        super.pressesCancelled(presses, with: event)
    }

    /// The presses that began on the page and haven't ended.
    private var pagePresses: [UIPress.PressType: UIPress] = [:]

    private var isCovered: Bool { presentedViewController != nil || (searchScreen != nil && searchKeysActive) }

    /// Before something covers the page: what is held on it is let go, as its end may not come here, and the renderer
    /// would go on repeating it.
    private func releasePagePresses() {
        holdingPlayPause?.invalidate()
        holdingPlayPause = nil
        for (type, press) in pagePresses where type != .menu { _ = page.take(press, isDown: false) }
        pagePresses.removeAll()
    }

    // MARK: Page

    // MARK: Search page

    /*
     * The Search page's keyboard in the page (`SearchScreen`): tvOS's search keyboard embedded over the page for as
     * long as the Search page shows, as Tubi's and Prime Video's are, whichever of its two tvOS draws and whether the
     * page has its sidebar or its top bar. The page hides its own field, lays its results out below the linear keys,
     * which scroll up with them (`tvos-search-scroll`), or beside the grid's (RendererBridge's search part). The remote
     * goes between the keys, the results and the page's navigation:
     * - Linear: Down to the results, Up from their top row back, or Back from anywhere in them.
     * - Grid: across from the last column to the results, and back from the results' first.
     * - Sidebar: toward it from the first key, or Back; away from it, or Back, returns to the keys.
     * - Top bar: Up from the keys, or Back; Down returns to the keys.
     */

    /// The Search page's keyboard, embedded over the page while it shows (`tvos-search-screen`).
    private var searchScreen: SearchScreen?
    /// The page's message that opened it, to build it again.
    private var searchMessage: Message?
    /// Where the page's navigation leaves room for the keys (RendererBridge's `searchPlace`), in the page's pixels.
    private struct SearchPlace: Equatable {
        var left: CGFloat = 0
        var right: CGFloat = 0
        /// The top bar's bottom.
        var top: CGFloat = 0
        var pageWidth: CGFloat = 0
        var topBar = false
        /// The page runs right to left, with its sidebar on the right.
        var rtl = false

        init() {}

        init(_ message: Message) {
            func number(_ key: String) -> CGFloat { CGFloat(message.number(key) ?? 0) }
            left = number("left")
            right = number("right")
            top = number("top")
            pageWidth = number("pageWidth")
            topBar = message.text("nav") == "top"
            rtl = message.flag("rtl") == true
        }

        func moved(from other: SearchPlace) -> Bool {
            topBar != other.topBar || rtl != other.rtl || abs(left - other.left) > 4 ||
                abs(right - other.right) > 4 || abs(top - other.top) > 4
        }
    }
    private var searchPlace = SearchPlace()
    /**
     * Has tvOS's focus while the page has the remote on the Search page, in place of the renderer's own (its FocusGrid):
     * that is a scroll view, and tvOS puts its search keyboard away as focus goes into one, and leaves it where it is
     * when what has focus doesn't scroll. The page's arrows and swipes come from the app anyway (`steers`).
     */
    private let searchHold = FocusHold()
    /// The space the keys were built in is the grid keyboard's, rather than the linear's.
    private var searchGrid = false
    /// How far into that space the grid keyboard was taken to be drawn (`KeyboardMemory.gridInset`), as it was placed.
    private var searchGridInset: CGFloat = 0
    /// The grid keyboard's keys are at the screen's right.
    private var searchGridAtRight = false
    /// How often the keys were built again on this visit, so tvOS going back and forth can't go on for ever.
    private var searchRebuilds = 0
    /// What has the remote on the Search page, unless it's the keys: whether it lies over them, and how far up they are.
    private var searchOwner: (covered: Bool, up: CGFloat)?
    /// Goes up as the keys are asked for, built again or gone, so that a wait to build them again is given up.
    private var searchTurn = 0
    private var searchNextText = ""
    private var searchFieldWatches: [NSObjectProtocol] = []
    /// Where tvOS had its keyboard before the last of those.
    private var searchReplaced: SearchScreen.Layout?
    /// The keys have the remote, rather than the page: false while its results or navigation have it.
    private var searchKeysActive = true
    /// Goes up with each click over the keys and each move between them, so a click with no move after it is told
    /// from one with (`awaitEdge`).
    private var searchKeyStep = 0
    /// When focus last moved between the keys.
    private var searchKeyMoved = Date.distantPast
    /// The arrow held down over the keys.
    private var searchKeyHeld: UIPress.PressType?
    /// How long a click's move has to come before it counts as one off the keys' edge.
    private static let searchMoveWait: TimeInterval = 0.35
    /// Play/Pause held over the keys, for the app menu; a short press is tvOS's, which switches its keyboard.
    private var keysPlayPause: Timer?
    private var searchFocusWatches: [NSObjectProtocol] = []

    /**
     * How far down the keys start beside a sidebar, in points of the 1080-high screen: the keys' container is moved down
     * this far, so tvOS's search field starts about where Tubi's does on the same Apple TV (judged from a photo of each).
     */
    private static let searchTop: CGFloat = 72
    /// Between the top bar and the keys under it.
    private static let searchBelowBar: CGFloat = 16
    /// Between the sidebar and the grid keyboard's keys.
    private static let searchGridLead: CGFloat = 24
    /// The space tvOS lays its grid keyboard out in, the one the WebKit app's keyboard over the page had: in a wider one
    /// its search field's line would run on over the results.
    private static let searchGridSize = CGSize(width: 840, height: 860)
    /// What the keys take of their space, their field and the line under them with it (`coverKeys`): the linear's height,
    /// and the grid's width.
    private static let searchCoverHeight: CGFloat = 232
    private static let searchCoverWidth: CGFloat = 690
    /// The far side of that space tvOS keeps clear, as it did there.
    private static let searchGridMargin: CGFloat = 120

    /**
     * The page reaches the screen's edges (`viewSafeAreaInsetsDidChange`), but the keys are laid out inside the margins
     * a TV shows all of, as tvOS lays its own out. Not beside the sidebar, where the keys start at its edge, nor at the
     * top, where the container itself is moved down (`placeSearchScreen`).
     */
    private func restoreSafeArea() {
        guard let searchScreen else { return }
        let added = additionalSafeAreaInsets
        let place = searchPlace
        let restored: UIEdgeInsets
        if searchGrid {
            restored = UIEdgeInsets(top: 0, left: place.rtl ? Self.searchGridMargin : 0,
                                    bottom: 0, right: place.rtl ? 0 : Self.searchGridMargin)
        } else {
            restored = UIEdgeInsets(top: 0, left: place.topBar || place.rtl ? -added.left : 0,
                                    bottom: -added.bottom, right: place.topBar || !place.rtl ? -added.right : 0)
        }
        if searchScreen.controller.additionalSafeAreaInsets != restored {
            searchScreen.controller.additionalSafeAreaInsets = restored
        }
    }

    /// Where the keys go, in the screen's points: clear of the sidebar, or of the top bar.
    private func searchEdges() -> (left: CGFloat, right: CGFloat, top: CGFloat) {
        let bounds = view.bounds
        let scale = searchPlace.pageWidth > 0 ? bounds.width / searchPlace.pageWidth : 1
        func points(_ pixels: CGFloat) -> CGFloat { min(max(0, (pixels * scale).rounded()), bounds.width / 2) }
        let top = searchPlace.topBar ? points(searchPlace.top) + Self.searchBelowBar : Self.searchTop
        return (points(searchPlace.left), points(searchPlace.right), top)
    }

    /**
     * The space tvOS lays its keyboard out in. Moved by the container's frame: tvOS places the keyboard by where the
     * container is, and took no notice of a top margin on it.
     *
     * The linear keys have the page's space, from the sidebar to the screen's other side, or under the top bar the
     * screen's whole width. The grid's have a space of the size tvOS drew them well in, put so that they land at the
     * sidebar's edge, or at the page's, for how far in tvOS draws them (`KeyboardMemory.gridInset`).
     */
    private func searchFrame() -> CGRect {
        let bounds = view.bounds
        let edges = searchEdges()
        guard searchGrid else {
            let left = searchPlace.topBar || searchPlace.rtl ? 0 : edges.left
            let right = searchPlace.topBar || !searchPlace.rtl ? 0 : edges.right
            return CGRect(x: left, y: edges.top, width: bounds.width - left - right, height: bounds.height - edges.top)
        }
        let size = CGSize(width: Self.searchGridSize.width, height: min(Self.searchGridSize.height, bounds.height - edges.top))
        let start = searchGridStart - searchGridInset
        let left = searchPlace.rtl ? bounds.width - start - size.width : start
        return CGRect(origin: CGPoint(x: left, y: edges.top), size: size)
    }

    /// Where the grid's keys should start, from the side the page starts on.
    private var searchGridStart: CGFloat {
        let edges = searchEdges()
        let edge = searchPlace.rtl ? edges.right : edges.left
        // Under the top bar, where the page's content starts, inside what a TV shows all of.
        return searchPlace.topBar ? max(edge, 80) : edge + Self.searchGridLead
    }

    private func placeSearchScreen() {
        // A frame set while they're scrolled up with the page would put them back.
        guard let searchScreen, searchScreen.keysUp == 0 else { return }
        let frame = searchFrame()
        if searchScreen.controller.view.frame != frame { searchScreen.controller.view.frame = frame }
    }

    // MARK: PressWatcher

    func noticed(_ press: UIPress) {
        guard searchScreen != nil, searchKeysActive, presentedViewController == nil else {
            searchKeyHeld = nil
            return
        }
        if let heading = Self.heading(press.type) {
            if press.phase == .began {
                searchKeyHeld = press.type
                // The linear keys are one row, so Up and Down are always off them.
                if !searchGrid, heading == .up || heading == .down {
                    leaveKeys(heading, clicked: true)
                } else {
                    awaitEdge(heading, clicked: true, wait: Self.searchMoveWait)
                }
            } else if press.phase == .ended || press.phase == .cancelled {
                searchKeyHeld = nil
            }
            return
        }
        switch (press.type, press.phase) {
        case (.playPause, .began):
            keysPlayPause?.invalidate()
            keysPlayPause = Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.keysPlayPause = nil
                    self?.showAppMenu()
                }
            }
        case (.playPause, .ended), (.playPause, .cancelled):
            keysPlayPause?.invalidate()
            keysPlayPause = nil
        default:
            break
        }
    }

    private static func heading(_ type: UIPress.PressType) -> UIFocusHeading? {
        switch type {
        case .upArrow: return .up
        case .downArrow: return .down
        case .leftArrow: return .left
        case .rightArrow: return .right
        default: return nil
        }
    }

    /**
     * tvOS's keyboard is one item to its focus system, spanning the window, and moves between its keys itself; each move
     * is a focus update heading the way it went, and one off its edge, with nowhere to go, makes none. So a click with
     * no move after it left the keys that way.
     */
    private func awaitEdge(_ heading: UIFocusHeading, clicked: Bool, wait: TimeInterval) {
        searchKeyStep += 1
        guard let screen = searchScreen, keysExit(heading, clicked: clicked) != nil else { return }
        // Until tvOS has once told of a move along the grid's keys, every click would look like one off their edge.
        if clicked, searchGrid, !KeyboardMemory.gridReportsMoves { return }
        let step = searchKeyStep
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.searchScreen === screen, self.searchKeysActive, self.searchKeyStep == step,
                  self.presentedViewController == nil else { return }
            self.leaveKeys(heading, clicked: clicked)
        }
    }

    /**
     * tvOS found nothing to move to that way from the keys: a swipe off their edge, as a click is seen before
     * (`noticed`). Not the end of a longer swipe along them, whose last move was only just now, nor a held arrow's.
     */
    private func keysBlocked(_ heading: UIFocusHeading) {
        guard searchScreen != nil, searchKeysActive, presentedViewController == nil, searchKeyHeld == nil,
              Date().timeIntervalSince(searchKeyMoved) > 0.3,
              let way = [UIFocusHeading.up, .down, .left, .right].first(where: { heading.contains($0) }),
              keysExit(way, clicked: false) != nil else { return }
        awaitEdge(way, clicked: false, wait: 0.1)
    }

    /// What the page does (`__aioTV`) as the remote goes off the keys that way, or nil where nothing lies there.
    private func keysExit(_ heading: UIFocusHeading, clicked: Bool) -> String? {
        if searchGrid {
            if heading == (searchGridAtRight ? .left : .right) { return "searchResults()" }
        } else if heading == .down {
            return "searchResults()"
        }
        if searchPlace.topBar { return heading == .up ? "searchTabs()" : nil }
        // A swipe along the keys can't open the sidebar, only a click from the first.
        return clicked && heading == (searchPlace.rtl ? .right : .left) ? "searchSidebar()" : nil
    }

    /// The page takes the remote, if it has something there, and says so (`tvos-search-owner`).
    private func leaveKeys(_ heading: UIFocusHeading, clicked: Bool) {
        guard let exit = keysExit(heading, clicked: clicked) else { return }
        NSLog("[search] off the keys by a %@: %@", clicked ? "click" : "swipe", exit)
        callTV(exit)
    }

    /*
     * The page's arrows are the app's own, as in the WebKit app: a click on the clickpad's edge, which repeats while
     * held, and a swipe, whose length says how far focus goes (`RemoteInput`). The renderer's come from tvOS's focus
     * instead, which goes by the swipe's speed, and quick ones put tvOS in its fast scrolling. While the page has the
     * remote, tvOS sees neither the arrows nor the swipes.
     */
    private let input = RemoteInput()

    private func setUpInput() {
        input.keyDown = { [weak self] key, repeated, swipe in
            guard let self else { return }
            guard self.pageHasRemote else { return self.input.interrupt() }
            // A held key repeats at the page's pace: while the page is still on the last repeat, the next is dropped
            // rather than queued, so focus doesn't run on after the key is let go.
            if repeated {
                guard !self.repeatInFlight else { return }
            }
            self.repeatInFlight = repeated
            self.callTV("arrow(\(self.jsString(key)),true,\(repeated),\(swipe))")
        }
        input.keyUp = { [weak self] key in
            guard let self else { return }
            self.repeatInFlight = false
            self.callTV("arrow(\(self.jsString(key)),false,false,false)")
        }
    }

    /// The page hasn't said it is done with a held key's last repeat (`tvos-repeated`).
    private var repeatInFlight = false

    /// The page has tvOS's focus: nothing of the app's or tvOS's (a menu, a keyboard) is over it.
    private var pageHasRemote: Bool {
        guard isStarted, presentedViewController == nil, searchScreen == nil || !searchKeysActive,
              let focused = UIFocusSystem.focusSystem(for: page)?.focusedItem as? UIView
        else { return false }
        return !pageTypes && focused.isDescendant(of: page)
    }

    private static func isArrow(_ press: UIPress) -> Bool {
        [.upArrow, .downArrow, .leftArrow, .rightArrow].contains(press.type)
    }

    func steers(_ press: UIPress) -> Bool {
        guard Self.isArrow(press) else { return false }
        // The rest of a press goes where it began, even with something opened over the page since.
        guard press.phase == .began ? pageHasRemote : input.owns(press) else { return false }
        input.press(press)
        return true
    }

    func steers(_ touches: Set<UITouch>) -> Bool {
        guard pageHasRemote else {
            input.interrupt()
            return false
        }
        input.touches(touches)
        return true
    }

    /// Whatever opens over the page takes the remote from it: a held arrow stops repeating into the page first.
    override func present(_ viewControllerToPresent: UIViewController, animated flag: Bool,
                          completion: (() -> Void)? = nil) {
        input.interrupt()
        releasePagePresses()
        super.present(viewControllerToPresent, animated: flag, completion: completion)
    }

    /// Over the keys, Menu is the page's Back (it leaves Search), not tvOS's, which would close the keyboard.
    func claims(_ press: UIPress) -> Bool {
        guard searchScreen != nil, searchKeysActive, presentedViewController == nil, press.type == .menu else {
            return false
        }
        if press.phase == .ended { sendToPage(["type": "back"]) }
        return true
    }

    /**
     * While the keys have the remote, tvOS's focus never goes to the renderer's view behind them. In that view, tvOS
     * moves nothing itself: a move there would be a second arrow beside the app's own (`steers`).
     */
    override func shouldUpdateFocus(in context: UIFocusUpdateContext) -> Bool {
        if searchScreen != nil, searchKeysActive, isStarted, let next = context.nextFocusedView,
           next.isDescendant(of: page) {
            if !context.focusHeading.isEmpty { keysBlocked(context.focusHeading) }
            return false
        }
        if !context.focusHeading.isEmpty, isStarted, pageHasRemote,
           context.previouslyFocusedView?.isDescendant(of: page) == true,
           context.nextFocusedView?.isDescendant(of: page) == true {
            return false
        }
        return super.shouldUpdateFocus(in: context)
    }

    // MARK: Search page messages

    /// The page's `tvos-search-screen`: the Search page showed, with its field's term, or went.
    private func searchScreenMessage(_ message: Message) {
        guard message.flag("open") == true else { return closeSearchScreen() }
        let place = SearchPlace(message)
        if let searchScreen {
            if let value = message.text("value") { setSearchText(value) }
            // Where the page's content starts moved: tvOS lays its keyboard out once, so the keys are built again there.
            if searchKeysActive, place.moved(from: searchPlace) {
                searchPlace = place
                rebuildSearchScreen()
            }
            return
        }
        // A later check from the page, for keys that are open; with none, nothing.
        if message.flag("resend") == true { return }
        // Only what the keys' field says, and they're being built again.
        if message.flag("picked") == true { return setSearchText(message.text("value") ?? "") }
        searchPlace = place
        searchRebuilds = 0
        searchReplaced = nil
        searchOwner = nil
        searchTurn += 1
        // The one tvOS drew last time.
        searchGrid = KeyboardMemory.grid
        let text = message.text("value") ?? ""
        guard message.flag("back") == true || (searchUp(message) > 0 && !searchGrid) else {
            return openSearchScreen(message, text: text, veiled: false)
        }
        // Back from a title, unseen: the page says next who has the remote. A moment later, for the still to be on screen.
        searchMessage = message
        searchNextText = text
        coverKeys()
        reopenSearchScreen(turn: searchTurn, veiled: true, after: 0.05)
    }

    /// A still of the page over where the keys come, on the way back from a title.
    private var searchCover: UIWindow?

    /**
     * tvOS draws its keyboard whole for one frame as it first shows it, whatever is set on its views by then: it flashed
     * over the page. A still of what the page has there lies over it for that long, in a window of its own above tvOS's.
     * See-through but for the still, and out of the remote's reach.
     */
    private func coverKeys() {
        searchCover?.isHidden = true
        searchCover = nil
        guard let scene = view.window?.windowScene else { return }
        searchGridInset = KeyboardMemory.gridInset(rtl: searchPlace.rtl)
        let space = searchFrame()
        let place = searchGrid
            ? CGRect(x: searchPlace.rtl ? space.maxX - Self.searchCoverWidth : space.minX, y: space.minY,
                     width: Self.searchCoverWidth, height: space.height)
            : CGRect(x: 0, y: space.minY - 8, width: view.bounds.width, height: Self.searchCoverHeight)
        guard let still = view.resizableSnapshotView(from: place, afterScreenUpdates: false, withCapInsets: .zero) else { return }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.backgroundColor = .clear
        window.isUserInteractionEnabled = false
        let holder = UIViewController()
        holder.view.backgroundColor = .clear
        still.frame = place
        holder.view.addSubview(still)
        window.rootViewController = holder
        window.isHidden = false
        searchCover = window
        // The page's artwork background would change around the still, not under it: a band of the old one stayed.
        callTV("keysStill(true)")
        // Whatever comes of the keys.
        uncoverKeys(after: 2)
    }

    /// The still off the page again, unless another has taken its place by then.
    private func uncoverKeys(after wait: TimeInterval) {
        guard let window = searchCover else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self, weak window] in
            guard let self, let window, self.searchCover === window else { return }
            self.searchCover = nil
            UIView.animate(withDuration: 0.15, animations: { window.alpha = 0 }, completion: { [weak self] _ in
                window.isHidden = true
                guard let self, self.searchCover == nil else { return }
                self.callTV("keysStill(false)")
            })
        }
    }

    /// How far up the page is scrolled, as it says, in the screen's points.
    private func searchUp(_ message: Message) -> CGFloat {
        guard let up = message.number("up"), let width = message.number("pageWidth"), width > 0 else { return 0 }
        return CGFloat(up / width) * view.bounds.width
    }

    /// The page's term, for the keys' field, or for the next one with the keys being built again.
    private func setSearchText(_ text: String) {
        searchNextText = text
        searchScreen?.setText(text)
    }

    /**
     * The keys again, in the space `searchFrame` now gives, with what was typed, and the remote with whatever had it.
     * A moment after the old ones went: built in the same turn, they were drawn and took focus but typed nothing.
     */
    private func rebuildSearchScreen(replacing layout: SearchScreen.Layout? = nil) {
        guard let searchScreen, searchMessage != nil else { return }
        searchRebuilds += 1
        searchReplaced = layout
        searchNextText = searchScreen.text
        let veiled = searchScreen.keysVeiled
        closeSearchScreen(keepEditing: true)
        searchTurn += 1
        reopenSearchScreen(turn: searchTurn, veiled: veiled, after: 0.05)
    }

    private func reopenSearchScreen(turn: Int, veiled: Bool, after wait: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.searchTurn == turn, self.searchScreen == nil, let message = self.searchMessage else { return }
            // Something else is being typed.
            guard self.presentedViewController == nil, !self.pageTypes else {
                return self.reopenSearchScreen(turn: turn, veiled: veiled, after: 0.25)
            }
            // Not seen until the page has the remote back (`searchLaidOut`), as what has it may lie over them.
            self.openSearchScreen(message, text: self.searchNextText, veiled: veiled || self.searchOwner != nil)
        }
    }

    /// The renderer's own full-screen keyboard types into a field in its view.
    private var pageTypes: Bool {
        page.subviews.contains { $0 is UITextField && $0.isFirstResponder } == true
    }

    /// Another field than the keys' starts or stops being typed in, over the Search page (`SearchScreen.stepAside`).
    private func watchFields() {
        guard searchFieldWatches.isEmpty else { return }
        for name in [UITextField.textDidBeginEditingNotification, UITextField.textDidEndEditingNotification] {
            let began = name == UITextField.textDidBeginEditingNotification
            searchFieldWatches.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, let screen = self.searchScreen, let field = note.object as? UITextField,
                          !screen.owns(field), !String(describing: type(of: field)).contains("Search") else { return }
                    if began { return screen.stepAside() }
                    guard screen.isAside else { return }
                    self.searchRebuilds = 0
                    self.rebuildSearchScreen()
                }
            })
        }
    }

    private func openSearchScreen(_ message: Message, text: String, veiled: Bool) {
        guard presentedViewController == nil, isStarted else { return }
        input.interrupt()
        releasePagePresses()
        searchMessage = message
        searchGridInset = KeyboardMemory.gridInset(rtl: searchPlace.rtl)
        let screen = SearchScreen(
            text: text,
            prompt: message.text("label") ?? "",
            onChange: { [weak self] text in
                guard let self else { return }
                self.callTV("input(\(self.jsString(text)))")
            }
        )
        screen.submitted = { [weak self] in self?.callTV("submitSearch()") }
        // After the screen's own turn, as it may be closed and built again for it.
        screen.layout = { [weak self, weak screen] layout in
            DispatchQueue.main.async {
                guard let self, let screen, self.searchScreen === screen else { return }
                self.searchLaidOut(layout)
            }
        }
        SearchScreen.showHosts()
        screen.unseen {
            addChild(screen.controller)
            view.insertSubview(screen.controller.view, aboveSubview: page)
            // In the page's view tree by now, which tells tvOS's keyboard views from the page's.
            if veiled { screen.veilKeys() }
            screen.controller.didMove(toParent: self)
            searchScreen = screen
            searchKeysActive = true
            searchKeyStep += 1
            searchKeyHeld = nil
            placeSearchScreen()
            restoreSafeArea()
            setNeedsFocusUpdate()
            updateFocusIfNeeded()
        }
        watchKeysFocus()
        watchFields()
    }

    /// The moves between the keys, and those that found nowhere to go (`awaitEdge`, `keysBlocked`).
    private func watchKeysFocus() {
        guard searchFocusWatches.isEmpty else { return }
        func watch(_ name: Notification.Name, _ then: @escaping @MainActor (TvPageController, UIFocusHeading) -> Void) {
            searchFocusWatches.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, let context = note.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey]
                        as? UIFocusUpdateContext, !context.focusHeading.isEmpty else { return }
                    then(self, context.focusHeading)
                }
            })
        }
        watch(UIFocusSystem.didUpdateNotification) { controller, _ in
            controller.searchKeyStep += 1
            controller.searchKeyMoved = Date()
            if controller.searchGrid, controller.searchKeysActive { KeyboardMemory.gridReportsMoves = true }
        }
        watch(UIFocusSystem.movementDidFailNotification) { controller, heading in controller.keysBlocked(heading) }
    }

    /**
     * The page has the remote: its results or its top bar, where the keys stay, or what lies over them, its sidebar or a
     * menu (`covered`), where they fade out of its way. The linear keys go where the page is scrolled to (`up`).
     */
    private func searchToPage(covered: Bool, up: CGFloat) {
        searchOwner = (covered, up)
        uncoverKeys(after: SearchScreen.unveilWait)
        guard let searchScreen else { return }
        searchScreen.setKeys(shown: !covered, up: up, animated: up == searchScreen.keysUp)
        guard searchKeysActive else { return }
        searchKeysActive = false
        // In the renderer's view, so that what's asked of the page's focus (`pageHasRemote`) holds for it, and its presses
        // go the page's way.
        if isStarted, searchHold.superview !== page {
            searchHold.frame = page.bounds
            searchHold.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            page.addSubview(searchHold)
        }
        searchHold.holds = true
        keysPlayPause?.invalidate()
        keysPlayPause = nil
        focusPage()
    }

    /// Focus onto the keys, if they have the remote and it isn't there yet: tvOS takes it there only once its keyboard
    /// has settled, a moment after it's drawn, so it's asked again until then.
    private func focusKeys(tries: Int = 0) {
        guard let searchScreen, searchKeysActive, presentedViewController == nil else { return }
        let system = UIFocusSystem.focusSystem(for: view)
        let focused = system?.focusedItem.map { String(describing: type(of: $0)) } ?? "nothing"
        guard !focused.contains("Keyboard") else { return }
        // Not getting there by itself: the keys' field starts editing, as a press onto them has it do.
        searchScreen.unseen {
            if tries == 8 { searchScreen.startEditing() }
            // Asked of this screen, which has the page's focus in it: tvOS ignores it of the keys, which don't.
            setNeedsFocusUpdate()
            updateFocusIfNeeded()
        }
        let now = system?.focusedItem.map { String(describing: type(of: $0)) } ?? "nothing"
        if now.contains("Keyboard") || tries == 20 {
            NSLog("[search] focus was on %@, now on %@ after %d tries", focused, now, tries + 1)
        }
        guard !now.contains("Keyboard"), tries < 20 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak searchScreen] in
            guard let self, let searchScreen, self.searchScreen === searchScreen else { return }
            self.focusKeys(tries: tries + 1)
        }
    }

    /// Back to the keys from the page.
    private func searchToKeys() {
        searchOwner = nil
        uncoverKeys(after: SearchScreen.unveilWait)
        guard let searchScreen else { return }
        // Before focus goes to them, as they may be off the screen; the page scrolls to its top alongside.
        searchScreen.setKeys(shown: true, up: 0)
        guard !searchKeysActive else { return }
        searchKeysActive = true
        searchHold.holds = false
        searchKeyStep += 1
        searchKeyHeld = nil
        setNeedsFocusUpdate()
        updateFocusIfNeeded()
    }

    /**
     * tvOS laid the keyboard out, and the page makes room for it: below the linear keys, beside the grid's, in its own
     * units, which it works out from the screen's width in points. Drawn as the other one than the space was for, or the
     * grid's away from where they should start, the keys are built again; both are remembered for the next visit, so
     * that comes once.
     */
    private func searchLaidOut(_ layout: SearchScreen.Layout) {
        let bounds = view.bounds
        // Only so often, whatever tvOS does; and not under the page's remote.
        let again = searchRebuilds < 2 && searchKeysActive
        NSLog("[search] %@ in %@, built for the %@ keyboard, %d again", String(describing: layout),
              String(describing: searchScreen?.controller.view.frame ?? .zero), searchGrid ? "grid" : "linear", searchRebuilds)
        if let old = searchReplaced, old == layout {
            // Built again, and tvOS has yet to put its keyboard there: this is where it was. Looked at once more, should
            // it stay.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self, weak screen = searchScreen] in
                guard let self, let screen, self.searchScreen === screen, self.searchReplaced == old else { return }
                self.searchReplaced = nil
                self.searchLaidOut(layout)
            }
            return
        }
        searchReplaced = nil
        switch layout {
        case let .linear(bottom):
            KeyboardMemory.grid = false
            if searchGrid {
                searchGrid = false
                if again { return rebuildSearchScreen(replacing: layout) }
            }
            focusKeys()
            callTV("searchKeys({layout:'linear',bottom:\(Int(bottom)),width:\(Int(bounds.width))})")
            remoteBack()
        case let .grid(keys):
            KeyboardMemory.grid = true
            guard searchGrid else {
                searchGrid = true
                if again { return rebuildSearchScreen(replacing: layout) }
                return giveUpKeys()
            }
            let frame = searchFrame()
            let start = searchPlace.rtl ? bounds.width - keys.maxX : keys.minX
            let off = start - searchGridStart
            KeyboardMemory.setGridInset(searchPlace.rtl ? frame.maxX - keys.maxX : keys.minX - frame.minX, rtl: searchPlace.rtl)
            if abs(off) > 12, again { return rebuildSearchScreen(replacing: layout) }
            // No room left for the results beside keys this far in.
            searchGridAtRight = keys.midX > bounds.midX
            let edge = searchGridAtRight ? keys.minX : keys.maxX
            guard (searchGridAtRight ? edge : bounds.width - edge) > bounds.width / 3 else { return giveUpKeys() }
            // tvOS had no keyboard yet to give focus to as the keys were asked for, and then waited for a press.
            focusKeys()
            callTV("searchKeys({layout:'grid',side:'\(searchGridAtRight ? "right" : "left")',edge:\(Int(edge)),"
                + "width:\(Int(bounds.width))})")
            remoteBack()
        }
    }

    /// The keys were built again while the page had the remote: drawn now, which takes tvOS's focus, they give it back.
    private func remoteBack() {
        guard searchKeysActive, let owner = searchOwner else { return unveilSoon() }
        searchToPage(covered: owner.covered, up: owner.up)
    }

    /// Back from a title whose result has gone, the page may have nothing to give the remote to: the keys then keep it, seen.
    private func unveilSoon() {
        guard let screen = searchScreen, screen.keysVeiled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self, weak screen] in
            guard let self, let screen, self.searchScreen === screen, self.searchKeysActive, screen.keysVeiled,
                  let message = self.searchMessage, self.searchUp(message) == 0 else { return }
            screen.setKeys(shown: true, up: 0)
            self.uncoverKeys(after: 0)
        }
    }

    /// The keys can't be fitted to the page: its own field until Search is left, which opens the renderer's keyboard on OK.
    private func giveUpKeys() {
        closeSearchScreen()
        callTV("searchKeysGone()")
    }

    /// The Search page went, or the page itself: the keys with it, and the remote back to the page.
    private func closeSearchScreen(keepEditing: Bool = false) {
        if !keepEditing {
            // Nor built again, should they be about to be.
            searchTurn += 1
            searchMessage = nil
            searchOwner = nil
            uncoverKeys(after: 0)
        }
        guard let screen = searchScreen else { return }
        searchScreen = nil
        searchHold.holds = false
        searchKeysActive = true
        keysPlayPause?.invalidate()
        keysPlayPause = nil
        for watch in searchFocusWatches { NotificationCenter.default.removeObserver(watch) }
        searchFocusWatches = []
        searchKeyHeld = nil
        screen.close()
        screen.controller.willMove(toParent: nil)
        screen.controller.view.removeFromSuperview()
        screen.controller.removeFromParent()
        focusPage()
        keepPageFocus()
        #if DEBUG
        logFocus()
        #endif
    }

    /**
     * The remote works in the page only while tvOS's focus is in its view (`pageHasRemote`). After the keys went, tvOS is
     * asked for it by name should it have ended up on nothing, as `setNeedsFocusUpdate` does nothing from there.
     */
    private func keepPageFocus(tries: Int = 0) {
        guard searchScreen == nil, presentedViewController == nil, isStarted else { return }
        let system = UIFocusSystem.focusSystem(for: view)
        if let system, system.focusedItem == nil {
            NSLog("[search] focus was on nothing after the keys went: asked for the page, %d", tries)
            system.requestFocusUpdate(to: page)
            system.updateFocusIfNeeded()
        }
        guard tries < 20 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.keepPageFocus(tries: tries + 1) }
    }

    #if DEBUG
    /// Where tvOS's focus is after the keys went, for the simulator walk.
    private func logFocus() {
        for wait in [0, 0.5, 2, 4, 7] {
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self else { return }
                let focused = UIFocusSystem.focusSystem(for: self.view)?.focusedItem
                NSLog("[search] %.1f s after the keys went, focus is on %@, the page %@ the remote", wait,
                      focused.map { String(describing: type(of: $0)) } ?? "nothing", self.pageHasRemote ? "has" : "hasn't")
            }
        }
    }
    #endif

    /// `rgb(r, g, b)` or `#rrggbb`, as the page gives a colour, or nil (as for `transparent`).
    static func pageColor(_ text: String) -> UIColor? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("#"), trimmed.count == 7, let value = UInt32(trimmed.dropFirst(), radix: 16) {
            return UIColor(red: CGFloat((value >> 16) & 0xff) / 255, green: CGFloat((value >> 8) & 0xff) / 255,
                           blue: CGFloat(value & 0xff) / 255, alpha: 1)
        }
        guard trimmed.hasPrefix("rgb"), let open = trimmed.firstIndex(of: "("),
              let close = trimmed.lastIndex(of: ")"), open < close else { return nil }
        let parts = trimmed[trimmed.index(after: open)..<close]
            .split(whereSeparator: { $0 == "," || $0 == " " || $0 == "/" })
            .compactMap { Double($0) }
        guard parts.count >= 3, parts.prefix(3).allSatisfy({ $0 >= 0 && $0 <= 255 }) else { return nil }
        // A see-through colour (`rgba(…, 0)`) is none.
        if parts.count >= 4, parts[3] <= 0 { return nil }
        return UIColor(red: parts[0] / 255, green: parts[1] / 255, blue: parts[2] / 255, alpha: 1)
    }

    /**
     * A searchable list's field (a picker's search box): tvOS's full-screen keyboard, typing into the field as it goes,
     * as the renderer's own keyboard can't be opened from the page there (RendererBridge, `tvos-keyboard`).
     */
    private func showListKeyboard(_ message: Message) {
        guard presentedViewController == nil else { return }
        let field = FieldKeyboard(
            text: message.text("value") ?? "",
            prompt: message.text("label") ?? "",
            keyboardType: .default,
            secure: false,
            onChange: { [weak self] text in
                guard let self else { return }
                self.callTV("input(\(self.jsString(text)))")
            },
            onClose: { [weak self] _ in
                self?.callTV("done()")
                self?.focusPage()
            }
        )
        present(field, animated: true)
    }


}

private final class TvEvents: Channel {
  weak var owner: TvPageController?
  init(owner: TvPageController) { self.owner = owner }
  func take(_ type: String, _ message: Message) -> Bool {
    guard let owner else { return false }
    return owner.receiveTV(type, message)
  }
}
