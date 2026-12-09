import AppKit

/// Nastavení vzdálených snímků z iPhonu.
enum RemoteSettings {
 static let confirmKey="remoteConfirmEachShot",soundKey="remoteShutterSound"
 /// Před každým snímkem z iPhonu se Mac zeptá; výchozí vypnuto.
 static var confirmEach:Bool{
  get{UserDefaults.standard.bool(forKey:confirmKey)}
  set{UserDefaults.standard.set(newValue,forKey:confirmKey)}
 }
 /// Zvuk závěrky po snímku z iPhonu; výchozí zapnuto.
 static var shutterSound:Bool{
  get{UserDefaults.standard.object(forKey:soundKey) as? Bool ?? true}
  set{UserDefaults.standard.set(newValue,forKey:soundKey)}
 }
}

/// Indikátor v pravém horním rohu: každý snímek z iPhonu a dotaz na povolení.
final class RemoteHUD:NSObject {
 static let shared=RemoteHUD()
 static let width:CGFloat=360
 /// Jak dlouho zůstane karta snímku vidět.
 static let shotVisible:TimeInterval=4
 /// „Povolit na 10 min“.
 static let allowWindow:TimeInterval=600
 private var panel:NSPanel?
 private var hideTimer:Timer?
 private var question:(answer:(Bool)->Void,device:UUID,timer:Timer)?
 /// Do kdy iPhone smí fotit bez dotazu.
 /// Monotónní čas; změna hodin systému povolení neprodlouží.
 private(set) var allowedUntil:[UUID:TimeInterval]=[:]
 var now:()->TimeInterval={RemoteCaptureService.uptime()}
 /// Test: karta se na obrazovku nekreslí.
 var presents=true
 private(set) var isShowing=false

 // MARK: Potvrzení

 /// Ptát se: zapnuté potvrzování a iPhone nemá dočasné povolení.
 func needsConfirmation(_ device:UUID)->Bool{RemoteSettings.confirmEach && !(allowedUntil[device].map{$0>now()} ?? false)}

 /// Bez potvrzování, nebo povoleno na čas: rovnou ano. Jinak karta s dotazem; bez odpovědi ne.
 func confirm(device:UUID,name:String,within:TimeInterval,answer:@escaping (Bool)->Void){
  guard RemoteSettings.confirmEach else{answer(true);return}
  if let until=allowedUntil[device],until>now(){answer(true);return}
  // Druhý dotaz naráz by předchozí zakryl; odmítne se.
  guard question == nil else{answer(false);return}
  let timer=Self.timer(within){[weak self] in self?.answerQuestion(false)}
  question=(answer,device,timer)
  showQuestion(name)
 }

 private func answerQuestion(_ ok:Bool,allowFor:TimeInterval?=nil){
  guard let q=question else{return}
  q.timer.invalidate();question=nil
  if let allowFor{allowedUntil[q.device]=now()+allowFor}
  hide()
  q.answer(ok)
 }
 @objc private func decline(){answerQuestion(false)}
 @objc private func allow(){answerQuestion(true)}
 @objc private func allowForWhile(){answerQuestion(true,allowFor:Self.allowWindow)}

 /// Odebraný iPhone přijde i o dočasné povolení.
 func forget(_ device:UUID){allowedUntil[device]=nil}

 // MARK: Snímek

 /// Karta po snímku; zvuk podle nastavení.
 func shot(name:String,index:Int,session:String?){
  if RemoteSettings.shutterSound{CaptureSound.playAlways()}
  // Dotaz má přednost; karta snímku by ho zakryla.
  guard question == nil else{return}
  let detail=[LF("%ld. snímek v sérii",index),session].compactMap{$0}.filter{!$0.isEmpty}.joined(separator:" · ")
  let card=DesignSurface(frame:NSRect(x:0,y:0,width:Self.width,height:64),fill:AppPalette.paper,radius:14);card.border=AppPalette.stroke
  let icon=NSImageView(frame:NSRect(x:14,y:20,width:24,height:24));icon.image=NSImage(systemSymbolName:"iphone",accessibilityDescription:nil);icon.contentTintColor=AppPalette.accent;card.addSubview(icon)
  card.addSubview(designLabel(LF("%@ vyfotil obrazovku",name),NSRect(x:50,y:33,width:296,height:18),weight:.semibold))
  card.addSubview(designLabel(detail,NSRect(x:50,y:13,width:296,height:16),size:12,color:AppPalette.secondary))
  present(card,interactive:false)
  hideTimer?.invalidate()
  hideTimer=Self.timer(Self.shotVisible){[weak self] in self?.hide()}
 }

 /// Před snímkem zmizí, aby nebyl na obrázku; dotaz tou dobou už je zodpovězený.
 func hideForCapture(){guard question == nil else{return};hide()}

 private func showQuestion(_ name:String){
  hideTimer?.invalidate()
  let card=DesignSurface(frame:NSRect(x:0,y:0,width:Self.width,height:110),fill:AppPalette.paper,radius:14);card.border=AppPalette.stroke
  card.addSubview(designLabel(LF("%@ chce vyfotit tuhle obrazovku",name),NSRect(x:14,y:80,width:332,height:18),weight:.semibold))
  card.addSubview(designLabel(L("Zapnuté potvrzování vzdálených snímků."),NSRect(x:14,y:60,width:332,height:16),size:12,color:AppPalette.secondary))
  card.addSubview(styledButton(L("Odmítnout"),role:.quiet,frame:NSRect(x:14,y:12,width:96,height:32),target:self,action:#selector(decline)))
  card.addSubview(styledButton(L("Povolit na 10 min"),frame:NSRect(x:114,y:12,width:142,height:32),target:self,action:#selector(allowForWhile)))
  let allow=styledButton(L("Povolit"),role:.primary,frame:NSRect(x:260,y:12,width:86,height:32),target:self,action:#selector(allow));allow.keyEquivalent="\r"
  card.addSubview(allow)
  present(card,interactive:true)
 }

 private func present(_ card:NSView,interactive:Bool){
  isShowing=true
  guard presents else{return}
  let p=panel ?? makePanel()
  p.contentView=card
  p.ignoresMouseEvents = !interactive
  let screen=NSScreen.screens.first ?? NSScreen.main
  let area=screen?.visibleFrame ?? NSRect(x:0,y:0,width:800,height:600)
  p.setFrame(NSRect(x:area.maxX-card.frame.width-14,y:area.maxY-card.frame.height-14,width:card.frame.width,height:card.frame.height),display:true)
  p.orderFrontRegardless()
  card.setAccessibilityElement(true);NSAccessibility.post(element:card,notification:.layoutChanged)
 }

 private func makePanel()->NSPanel{
  let p=NSPanel(contentRect:NSRect(x:0,y:0,width:Self.width,height:64),styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:true)
  p.level = .statusBar;p.isOpaque=false;p.backgroundColor = .clear;p.hasShadow=true
  p.collectionBehavior=[.canJoinAllSpaces,.fullScreenAuxiliary,.stationary,.ignoresCycle]
  p.hidesOnDeactivate=false;p.isReleasedWhenClosed=false;p.becomesKeyOnlyIfNeeded=true
  // Indikátor nesmí skončit na snímku.
  p.sharingType = .none
  panel=p;return p
 }

 private func hide(){hideTimer?.invalidate();hideTimer=nil;isShowing=false;panel?.orderOut(nil)}
 /// Časovač běží i při otevřeném menu nebo modálním okně.
 private static func timer(_ interval:TimeInterval,_ fire:@escaping ()->Void)->Timer{
  let t=Timer(timeInterval:interval,repeats:false){_ in fire()};RunLoop.main.add(t,forMode:.common);return t
 }

 /// Stav pro test: dotaz otevřený a zda je karta vidět.
 var isAsking:Bool{question != nil}
 var isVisible:Bool{isShowing}
 /// Test: odpověď jako kliknutím.
 func answerForTest(_ ok:Bool,allowFor:TimeInterval?=nil){answerQuestion(ok,allowFor:allowFor)}
}
