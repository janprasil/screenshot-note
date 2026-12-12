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
}

extension AppDelegate {
 func application(_ application:NSApplication,open urls:[URL]){
  // Víc odkazů najednou (dvojklik) otevře jen první platný.
  guard let id=urls.lazy.compactMap({CaptureLink.session(from:$0,scheme:CaptureLink.scheme)}).first else{return}
  openLinkedSession(id.uuidString.lowercased())
 }

 /// Uložená relace s tímto ID ve složce, kam jde ukládat bez dialogu.
 private func linkedSession(_ id:String)->(topic:Topic,session:PreviousSession)?{
  for topic in Topics.all where topic.savesLocally && !Topics.hasNoLocalDirectory(topic) && !FolderDialogs.isMissing(topic){
   if let found=((try? previousSessions(for:topic)) ?? []).first(where:{$0.target.session?.lowercased() == id}){return (topic,found)}
  }
  return nil
 }

 func openLinkedSession(_ id:String){
  NSApp.activate(ignoringOtherApps:true)
  // Otevřené okno té relace se jen ukáže; cizí rozpracované okno se nemění.
  if let composer{
   if composer.draft.previous?.session?.lowercased() == id{composer.reveal()}
   else{showError(L("Otevřené okno poznámky nejdřív ulož nebo zavři a odkaz z webu otevři znovu."))}
   return
  }
  guard !isBusy else{showError(L("Screenshot Note právě pracuje. Odkaz z webu otevři znovu za chvíli."));return}
  guard let found=linkedSession(id) else{
   showError(L("Tahle relace na tomto Macu není. Zkontroluj, že je její složka synchronizovaná a stažená, a odkaz otevři znovu."))
   return
  }
  // V týmové složce smí do cizí relace přidávat jen autor nebo správce.
  if found.topic.cloudFolderID != nil,!(UUID(uuidString:id).map{CloudFolders.shared.mayChange($0,topic:found.topic)} ?? false){
   showError(L("Do této relace nemůžeš přidávat snímky."));return
  }
  do{
   let(parked,root)=try workingCopy()
   // Rozpracovaný koncept má přednost; odkaz ho nepřepíše.
   if !parked.images.isEmpty || !parked.comment.isEmpty || !(parked.title ?? "").isEmpty{
    try? fm.removeItem(at:root);session=nil
    showError(L("Máš rozpracovanou relaci. Ulož ji nebo zahoď a odkaz z webu otevři znovu."));return
   }
   do{present(try workingDraft(from:found.session,topic:found.topic,root:root),root:root);composer?.reveal()}
   catch{try? fm.removeItem(at:root);session=nil;throw error}
  }catch{showError(error.localizedDescription)}
 }
}
