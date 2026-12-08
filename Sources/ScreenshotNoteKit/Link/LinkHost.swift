import CryptoKit
import Foundation
import Network
import ScreenshotNoteLink
import SystemConfiguration

/// Spárovaný iPhone. Klíč je tajný.
struct LinkDevice:Equatable{let id:UUID;var name:String;var key:Data;var pairedAt:Date}

/// Spárované iPhony a stálé ID Macu.
protocol LinkDeviceStore:AnyObject{
 var macID:UUID{get}
 func load()->[LinkDevice]
 func save(_ devices:[LinkDevice])
}

/// Zařízení jen v paměti; Klíčenka přijde s #116. ID Macu je stálé.
final class MemoryLinkDeviceStore:LinkDeviceStore{
 let macID:UUID;private var devices:[LinkDevice]=[]
 init(macID:UUID){self.macID=macID}
 static func standard()->MemoryLinkDeviceStore{
  let key="linkMacID",defaults=UserDefaults.standard
  if let raw=defaults.string(forKey:key),let id=UUID(uuidString:raw){return MemoryLinkDeviceStore(macID:id)}
  let id=UUID();defaults.set(id.uuidString,forKey:key);return MemoryLinkDeviceStore(macID:id)
 }
 func load()->[LinkDevice]{devices}
 func save(_ devices:[LinkDevice]){self.devices=devices}
}

/// Ověřené spojení s iPhonem.
final class LinkPeer:@unchecked Sendable{
 let deviceID:UUID;let deviceName:String;fileprivate let link:LinkConnection
 fileprivate init(deviceID:UUID,deviceName:String,link:LinkConnection){self.deviceID=deviceID;self.deviceName=deviceName;self.link=link}
 func send(_ frame:Frame){link.send(frame)}
 func close(){link.cancel()}
}

/// iPhone čeká na potvrzení kódu na Macu.
struct LinkPairingRequest:Equatable{let phoneID:UUID;let phoneName:String;let code:String}

/// Listener pro iPhony: Bonjour `_snlink._tcp` i peer-to-peer, ověření zařízení a párování.
/// Stav žije na sériové frontě `queue`; zpětná volání běží na ní.
final class LinkHost:@unchecked Sendable{
 static let shared=LinkHost(store:MemoryLinkDeviceStore.standard(),macName:LinkHost.computerName())
 /// Rozpracované rámce jednoho spojení; nad limitem se nečte.
 static let receiveBudget=8<<20
 static let maxConnections=8
 /// Neověřené spojení se zavře; čekající párování ne, to má vlastní platnost pozvánky.
 static let authTimeout:TimeInterval=15

 let queue=DispatchQueue(label:"cz.janprasil.screenshotnote.link-host")
 let store:LinkDeviceStore;let macName:String;let advertise:Bool

 /// Požadavek ověřeného iPhonu, v pořadí příchodu. `done` se volá jednou, až rámec není potřeba.
 var onRequest:((Frame,LinkPeer,_ done:@escaping ()->Void)->Void)?
 var onPairingRequest:((LinkPairingRequest)->Void)?
 /// Párování skončilo bez spárování (odpojení, nová pozvánka, odmítnutí).
 var onPairingEnded:(()->Void)?
 var onPaired:((LinkDevice)->Void)?
 /// Listener přijímá (port), nebo neběží (nil).
 var onListening:((NWEndpoint.Port?)->Void)?

 /// `received`/`released`: pořadí rámců; limit se uvolňuje jen za souvislou řadu hotových.
 private struct Connection{let link:LinkConnection;var peer:LinkPeer?;var nonce:Data?;var received=0;var released=0;var completed:Set<Int>=[]}
 private struct PendingPair{let link:LinkConnection;let request:PairRequest;let inviteID:UUID;let deviceKey:Data;let code:String}

 private var devices:[LinkDevice]
 private var invite:PairingInvite?;private var inviteUsed=false
 private var pendingPair:PendingPair?
 private var connections:[ObjectIdentifier:Connection]=[:]
 private var listener:LinkListener?;private var port:NWEndpoint.Port = .any
 /// Starý listener se ruší; nový se spustí až po uvolnění portu.
 private var stopping=false
 /// Aktuální listener je ve stavu ready.
 private var listening=false
 private var waiters:[(Bool)->Void]=[]
 private var enabled=false

 init(store:LinkDeviceStore,macName:String,advertise:Bool=true){
  self.store=store;self.macName=macName;self.advertise=advertise;devices=store.load()
  queue.setSpecific(key:onQueue,value:())
 }

 private let onQueue=DispatchSpecificKey<Void>()
 /// Veřejné metody jdou volat i ze zpětných volání, která už běží na frontě.
 private func sync<T>(_ work:()->T)->T{DispatchQueue.getSpecific(key:onQueue) != nil ? work():queue.sync(execute:work)}

 static func computerName()->String{(SCDynamicStoreCopyComputerName(nil,nil) as String?) ?? "Mac"}

 // MARK: Řízení

 /// Spustí listener, pokud je komu naslouchat; jinak čeká na párování.
 func start(){queue.async{[self] in enabled=true;refresh()}}

 func stop(){
  sync{
   enabled=false
   for c in connections.values{c.link.cancel()}
   connections.removeAll();pendingPair=nil
   refresh()
  }
 }

 var pairedDevices:[LinkDevice]{sync{devices}}
 var listeningPort:NWEndpoint.Port?{sync{listening ? port:nil}}

 /// Nová pozvánka do QR kódu; předchozí a čekající párování končí.
 func openPairing()->PairingInvite{
  sync{
   endPendingPair(.inviteExpired)
   let fresh=PairingInvite(macID:store.macID,macName:macName)
   invite=fresh;inviteUsed=false
   refresh()
   // Po vypršení pozvánky zmizí její klíč z listeneru.
   queue.asyncAfter(deadline:.now()+PairingInvite.lifetime+1){[weak self] in
    guard let self,self.invite?.inviteID == fresh.inviteID else{return}
    self.endPendingPair(.inviteExpired);self.invite=nil;self.refresh()
   }
   return fresh
  }
 }

 func closePairing(){
  sync{endPendingPair(.inviteExpired);invite=nil;refresh()}
 }

 /// Potvrzení musí jmenovat zobrazený kód. Vrací false, když kód nesedí nebo párování už neplatí.
 @discardableResult func confirmPairing(code:String)->Bool{
  sync{
   guard let p=pendingPair,digits(code) == digits(p.code) else{return false}
   pendingPair=nil
   guard let invite,p.inviteID == invite.inviteID,!invite.isExpired(),!inviteUsed else{reject(p.link,.inviteExpired);onPairingEnded?();return false}
   let r=p.request
   let previous=devices.first{$0.id == r.phoneID}
   let device=LinkDevice(id:r.phoneID,name:r.phoneName,key:p.deviceKey,pairedAt:Date())
   // Spojení se starým klíčem končí až po úspěchu; při selhání zůstane platný starý klíč.
   let oldConnections=connections.filter{$0.value.peer?.deviceID == r.phoneID}.map(\.key)
   devices.removeAll{$0.id == r.phoneID};devices.append(device);store.save(devices)
   inviteUsed=true
   let macID=store.macID,macName=macName
   // Klíč platí dřív, než se iPhone dozví, že je spárovaný.
   refresh{[weak self] ok in
    guard let self else{return}
    guard ok else{self.rollback(device,to:previous);self.reject(p.link,.inviteExpired);self.onPairingEnded?();return}
    p.link.send(Frame(.pairAccepted(PairAccepted(macID:macID,macName:macName)))){[weak self] error in
     self?.queue.async{
      guard let self else{return}
      if error != nil{self.rollback(device,to:previous);self.onPairingEnded?();return}
      for id in oldConnections{self.connections.removeValue(forKey:id)?.link.cancel()}
      self.onPaired?(device)
     }
    }
   }
   return true
  }
 }

 /// Vrátí předchozí klíč iPhonu, pokud mezitím nepřišlo jiné párování nebo odebrání.
 private func rollback(_ device:LinkDevice,to previous:LinkDevice?){
  guard let i=devices.firstIndex(where:{$0.id == device.id}),devices[i] == device else{return}
  if let previous{devices[i]=previous}else{devices.remove(at:i)}
  store.save(devices);refresh()
 }

 func declinePairing(){
  sync{
   guard let p=pendingPair else{return}
   pendingPair=nil;reject(p.link,.pairingDeclined);onPairingEnded?()
  }
 }

 /// Odebere iPhone; jeho otevřená spojení končí hned.
 func revoke(_ deviceID:UUID){
  sync{
   devices.removeAll{$0.id == deviceID};store.save(devices)
   closeConnections(of:deviceID)
   refresh()
  }
 }

 // MARK: Listener

 private var shouldRun:Bool{
  guard enabled else{return false}
  if !devices.isEmpty{return true}
  return invite.map{!inviteUsed && !$0.isExpired()} ?? false
 }

 private func keys()->[String:SymmetricKey]{
  var keys:[String:SymmetricKey]=[:]
  for d in devices{keys[LinkCrypto.deviceIdentity(d.id)]=LinkCrypto.devicePSK(d.key)}
  if let invite,!inviteUsed,!invite.isExpired(){keys[invite.pskIdentity]=invite.psk}
  return keys
 }

 /// Listener s aktuálními klíči na stejném portu. Restarty jdou za sebou; `ready` dostane výsledek.
 private func refresh(_ ready:((Bool)->Void)?=nil){
  if let ready{waiters.append(ready)}
  // Nový listener vznikne po zrušení starého, s klíči platnými v tu chvíli.
  if stopping{return}
  if let old=listener{
   listener=nil;listening=false;stopping=true
   old.onState={[weak self] state in
    guard case .cancelled=state else{return}
    old.onState=nil
    self?.queue.async{self?.stopping=false;self?.startListener()}
   }
   old.cancel()
   return
  }
  startListener()
 }

 private func startListener(retry:Bool=true){
  guard shouldRun else{onListening?(nil);flush(false);return}
  do{
   let l=try LinkListener(macID:store.macID,macName:macName,keys:keys(),port:port,advertise:advertise)
   l.onState={[weak self,weak l] state in
    self?.queue.async{
     guard let self,let l,self.listener === l else{return}
     switch state{
     case .ready:
      if let p=l.port{self.port=p}
      self.listening=true
      self.onListening?(self.port);self.flush(true)
     case .failed(let error):
      NSLog("iPhone link listener failed: %@","\(error)")
      self.listener=nil;self.listening=false;l.cancel()
      // Port mohl mezitím obsadit někdo jiný; iPhone najde Mac přes Bonjour i na novém.
      if retry && self.port != .any{self.port = .any;self.startListener(retry:false)}
      else{self.onListening?(nil);self.flush(false)}
     default:break
     }
    }
   }
   // Spojení od listeneru, který mezitím skončil, se zavře.
   l.onConnection={[weak self,weak l] c in
    guard let self else{c.cancel();return}
    self.queue.sync{
     guard self.enabled,let l,self.listener === l else{c.cancel();return}
     self.attach(c)
    }
   }
   listener=l
   l.start()
  }catch{
   NSLog("iPhone link listener: %@",error.localizedDescription)
   onListening?(nil);flush(false)
  }
 }

 private func flush(_ ok:Bool){let w=waiters;waiters.removeAll();for f in w{f(ok)}}

 // MARK: Spojení

 private func attach(_ c:LinkConnection){
  guard connections.count < Self.maxConnections else{c.cancel();return}
  let id=ObjectIdentifier(c)
  c.receiveBudget=Self.receiveBudget
  connections[id]=Connection(link:c)
  c.onFrame={[weak self] frame in self?.queue.async{self?.handle(frame,id:id)}}
  // Zpětná volání drží jen ID; spojení samo sebe nesmí držet.
  c.onClose={[weak self] _ in
   self?.queue.async{
    guard let self else{return}
    self.connections[id]=nil
    if let p=self.pendingPair,ObjectIdentifier(p.link) == id{self.pendingPair=nil;self.onPairingEnded?()}
   }
  }
  queue.asyncAfter(deadline:.now()+Self.authTimeout){[weak self] in
   guard let self,let conn=self.connections[id],conn.peer == nil,self.pendingPair.map({ObjectIdentifier($0.link) != id}) ?? true else{return}
   conn.link.cancel()
  }
 }

 private func handle(_ frame:Frame,id:ObjectIdentifier){
  guard let conn=connections[id] else{return}
  let c=conn.link,seq=conn.received
  connections[id]?.received+=1
  switch frame.message{
  case .pairRequest(let r):
   complete(seq,id:id);pairRequest(r,from:c)
  case .hello(let h):
   complete(seq,id:id);hello(h,id:id)
  default:
   // Zařízení mohlo být mezitím odebrané.
   guard let peer=conn.peer,devices.contains(where:{$0.id == peer.deviceID}) else{complete(seq,id:id);reject(c,.notPaired);return}
   guard let onRequest else{complete(seq,id:id);return}
   onRequest(frame,peer){[weak self] in self?.queue.async{self?.complete(seq,id:id)}}
  }
 }

 /// Rámec je hotový; spojení dostane zpět limit za souvislou řadu od nejstaršího.
 private func complete(_ seq:Int,id:ObjectIdentifier){
  guard var conn=connections[id],seq >= conn.released else{return}
  conn.completed.insert(seq)
  while conn.completed.remove(conn.released) != nil{conn.released+=1;conn.link.processed()}
  connections[id]=conn
 }

 private func pairRequest(_ r:PairRequest,from c:LinkConnection){
  guard let invite,r.inviteID == invite.inviteID else{reject(c,.inviteUsed);return}
  guard !invite.isExpired() else{reject(c,.inviteExpired);return}
  guard !inviteUsed,pendingPair == nil else{reject(c,.inviteUsed);return}
  let macNonce=LinkCrypto.randomBytes(16)
  let ephemeral=Curve25519.KeyAgreement.PrivateKey()
  let macKey=ephemeral.publicKey.rawRepresentation
  guard let deviceKey=try? LinkCrypto.deviceKey(privateKey:ephemeral,peerKey:r.phoneKey,secret:invite.secret,phoneKey:r.phoneKey,macKey:macKey) else{reject(c,.malformed);return}
  let code=LinkCrypto.verificationCode(secret:invite.secret,phoneNonce:r.phoneNonce,macNonce:macNonce,phoneKey:r.phoneKey,macKey:macKey)
  pendingPair=PendingPair(link:c,request:r,inviteID:invite.inviteID,deviceKey:deviceKey,code:code)
  c.send(Frame(.pairChallenge(macNonce:macNonce,macKey:macKey)))
  onPairingRequest?(LinkPairingRequest(phoneID:r.phoneID,phoneName:r.phoneName,code:code))
 }

 private func hello(_ h:Hello,id:ObjectIdentifier){
  guard var conn=connections[id] else{return}
  let c=conn.link
  guard h.version == linkProtocolVersion else{reject(c,.versionMismatch);return}
  guard let device=devices.first(where:{$0.id == h.deviceID}) else{reject(c,.notPaired);return}
  if let proof=h.proof,let nonce=conn.nonce{
   conn.nonce=nil
   guard LinkCrypto.verify(proof:proof,deviceKey:device.key,nonce:nonce,deviceID:device.id) else{reject(c,.badProof);return}
   conn.peer=LinkPeer(deviceID:device.id,deviceName:device.name,link:c)
   connections[id]=conn
   c.send(Frame(.ready(macID:store.macID,macName:macName)))
  }else{
   let nonce=LinkCrypto.randomBytes(16)
   conn.nonce=nonce;connections[id]=conn
   c.send(Frame(.challenge(nonce:nonce)))
  }
 }

 private func closeConnections(of deviceID:UUID){
  for (id,conn) in connections where conn.peer?.deviceID == deviceID{connections[id]=nil;conn.link.cancel()}
 }

 private func endPendingPair(_ code:LinkErrorCode){
  guard let p=pendingPair else{return}
  pendingPair=nil;reject(p.link,code);onPairingEnded?()
 }

 private func reject(_ c:LinkConnection,_ code:LinkErrorCode){c.send(Frame(.error(code))){_ in c.cancel()}}

 private func digits(_ s:String)->String{s.filter(\.isNumber)}
}
