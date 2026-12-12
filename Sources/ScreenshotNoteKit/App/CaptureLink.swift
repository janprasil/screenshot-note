import AppKit

/// Odkaz z webu „Fotit do relace“: `<schéma>://capture?session=<uuid>` otevře okno uložené relace k doplnění.
/// Odkaz umí spustit jakákoli stránka: nic neuloží, nenahraje ani nepřepne účet, jen otevře okno, jako by uživatel relaci vybral sám.
enum CaptureLink {
 /// Schéma podle prostředí buildu (Info.plist); staging a lokální build mají vlastní.
 static var scheme:String?{
  let types=Bundle.main.object(forInfoDictionaryKey:"CFBundleURLTypes") as? [[String:Any]]
  return (types?.first?["CFBundleURLSchemes"] as? [String])?.first?.lowercased()
 }

 /// ID relace z odkazu; cokoli jiného (cizí schéma, jiná cesta, další parametry) je nil.
 static func session(from url:URL,scheme:String?)->UUID?{
  guard let scheme,url.scheme?.lowercased() == scheme,url.host?.lowercased() == "capture",url.path.isEmpty || url.path == "/",
        url.user == nil,url.password == nil,url.fragment == nil,
        let items=URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems,items.count == 1,
        items[0].name == "session",let value=items[0].value,value.count == 36 else{return nil}
  return UUID(uuidString:value)
 }

 /// Odkaz, který spustil appku: AppKit ho může doručit dřív, než doběhne start (cloud, obnova konceptu).
 /// Čte a mění se jen z hlavního vlákna (delegát aplikace a jeho dispatch na main).
 nonisolated(unsafe) static var ready=false
 nonisolated(unsafe) static var pending:String?
}

extension AppDelegate {
 func application(_ application:NSApplication,open urls:[URL]){
  // Víc odkazů najednou (dvojklik) otevře jen první platný.
  guard let id=urls.lazy.compactMap({CaptureLink.session(from:$0,scheme:CaptureLink.scheme)}).first else{return}
  // Před koncem startu počká; otevře ho applicationDidFinishLaunching.
  guard CaptureLink.ready else{CaptureLink.pending=id.uuidString.lowercased();return}
  openLinkedSession(id.uuidString.lowercased())
 }

 /// Volá konec applicationDidFinishLaunching: od teď se odkazy otevírají hned, čekající se otevře.
 func captureLinksReady(){
  CaptureLink.ready=true
  guard let id=CaptureLink.pending else{return}
  CaptureLink.pending=nil
  DispatchQueue.main.async{[weak self] in self?.openLinkedSession(id)}
 }

 /// Uložená relace s tímto ID v cloudové složce, kam jde ukládat bez dialogu. Odkaz přichází z webu, takže
 /// lokální kopie (třeba po vypnutí synchronizace) cílem není; cloudové složky se při čtení ani nepřevádějí.
 private func linkedSession(_ id:String)->(topic:Topic,session:PreviousSession)?{
  let topics=Topics.all.filter{$0.cloudFolderID != nil && $0.savesLocally && !Topics.hasNoLocalDirectory($0) && !FolderDialogs.isMissing($0)}
  // Nejdřív index: čte se (a případně převádí na nový formát) jen složka, kde relace je, ne všechny.
  let file=SessionIndex.shared.all.first{$0.id.lowercased() == id}.map{URL(fileURLWithPath:$0.file).standardizedFileURL.path}
  let likely=file.map{path in topics.filter{path.hasPrefix(URL(fileURLWithPath:$0.folder).standardizedFileURL.path+"/")}} ?? []
  // Index může ukazovat na starou složku (přesun ve Finderu); pak se projdou i ostatní.
  for topic in likely+topics.filter({topic in !likely.contains{$0.id == topic.id}}){
   if let found=((try? previousSessions(for:topic)) ?? []).first(where:{$0.target.session?.lowercased() == id}){return (topic,found)}
  }
  return nil
 }

 func openLinkedSession(_ id:String,attempt:Int=0){
  // Během snímání (i před zpožděným snímkem) se nic neukazuje, okno ani dotaz by skončily ve snímku; zkusí se znovu.
  // Stejně se počká na zavření modálního dialogu (třeba potvrzení smazání v cloudu); druhý dialog by se mu vnutil.
  if isBusy || !dialogsAllowed{
   // Po pěti minutách se pokus potichu zahodí; hláška by vzala fokus rozpracovanému snímání nebo dialogu.
   if attempt<300{DispatchQueue.main.asyncAfter(deadline:.now()+1){[weak self] in self?.openLinkedSession(id,attempt:attempt+1)}}
   return
  }
  NSApp.activate(ignoringOtherApps:true)
  // Otevřené okno té relace se jen ukáže; cizí rozpracované okno se nemění.
  if let composer{
   if composer.draft.previous?.session?.lowercased() == id{composer.reveal()}
   else{showError(L("Otevřené okno poznámky nejdřív ulož nebo zavři a odkaz z webu otevři znovu."))}
   return
  }
  guard let found=linkedSession(id) else{
   showError(L("Tahle relace na tomto Macu není. Zkontroluj, že je její složka synchronizovaná a stažená, a odkaz otevři znovu."))
   return
  }
  // V týmové složce smí do cizí relace přidávat jen autor nebo správce.
  if found.topic.cloudFolderID != nil,!(UUID(uuidString:id).map{CloudFolders.shared.mayChange($0,topic:found.topic)} ?? false){
   showError(L("Do této relace nemůžeš přidávat snímky."));return
  }
  // Rozpracovaný koncept má přednost; odkaz ho jen čte, nemění ani neřeší jeho cíl (to dělá běžné otevření z menu).
  // Nečitelný koncept se nebere jako prázdný: odkaz by ho mohl nechat přepsat.
  let parked:Draft
  do{parked=try readDraft(draftRoot)}catch{showError(error.localizedDescription);return}
  if !parked.images.isEmpty || !parked.comment.isEmpty || !(parked.title ?? "").isEmpty{
   showError(L("Máš rozpracovanou relaci. Ulož ji nebo zahoď a odkaz z webu otevři znovu."));return
  }
  let root=fm.temporaryDirectory.appendingPathComponent("ScreenshotNote-"+UUID().uuidString)
  do{
   try fm.createDirectory(at:root,withIntermediateDirectories:true)
   let draft=try workingDraft(from:found.session,topic:found.topic,root:root)
   session=root;present(draft,root:root);composer?.reveal()
  }catch{try? fm.removeItem(at:root);session=nil;showError(error.localizedDescription)}
 }
}
