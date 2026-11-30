import AppKit

/// Aplikace, ve které jde otevřít místní složku relace.
struct FolderApp:Equatable {
 let bundleID:String;let fallbackName:String
 var url:URL?{NSWorkspace.shared.urlForApplication(withBundleIdentifier:bundleID)}
 var name:String{url.map{fm.displayName(atPath:$0.path).replacingOccurrences(of:".app",with:"")} ?? fallbackName}
 var icon:NSImage{let image=url.map{NSWorkspace.shared.icon(forFile:$0.path)} ?? NSImage(systemSymbolName:"folder",accessibilityDescription:nil)!;image.size=NSSize(width:16,height:16);return image}
}

/// Otevření složky v Obsidianu, editoru, IDE nebo Finderu; poslední volba se pamatuje.
enum OpenIn {
 static let key="openFolderApp"
 static let finder=FolderApp(bundleID:"com.apple.finder",fallbackName:"Finder")
 static let obsidian="md.obsidian"
 // Pořadí nabídky i výchozí volby: Obsidian, VS Code, Cursor, další editory a IDE, terminály, Finder.
 static let known:[FolderApp]=[
  FolderApp(bundleID:obsidian,fallbackName:"Obsidian"),
  FolderApp(bundleID:"com.microsoft.VSCode",fallbackName:"Visual Studio Code"),
  FolderApp(bundleID:"com.todesktop.230313mzl4w4u92",fallbackName:"Cursor"),
  FolderApp(bundleID:"com.exafunction.windsurf",fallbackName:"Windsurf"),
  FolderApp(bundleID:"dev.zed.Zed",fallbackName:"Zed"),
  FolderApp(bundleID:"com.vscodium",fallbackName:"VSCodium"),
  FolderApp(bundleID:"com.sublimetext.4",fallbackName:"Sublime Text"),
  FolderApp(bundleID:"com.panic.Nova",fallbackName:"Nova"),
  FolderApp(bundleID:"com.barebones.bbedit",fallbackName:"BBEdit"),
  FolderApp(bundleID:"abnerworks.Typora",fallbackName:"Typora"),
  FolderApp(bundleID:"com.jetbrains.intellij",fallbackName:"IntelliJ IDEA"),
  FolderApp(bundleID:"com.jetbrains.intellij.ce",fallbackName:"IntelliJ IDEA CE"),
  FolderApp(bundleID:"com.jetbrains.WebStorm",fallbackName:"WebStorm"),
  FolderApp(bundleID:"com.apple.dt.Xcode",fallbackName:"Xcode"),
  FolderApp(bundleID:"com.apple.Terminal",fallbackName:"Terminal"),
  FolderApp(bundleID:"com.googlecode.iterm2",fallbackName:"iTerm"),
  finder,
 ]
 static var installed:[FolderApp]{known.filter{$0==finder || $0.url != nil}}
 static var current:FolderApp {
  let apps=installed,saved=UserDefaults.standard.string(forKey:key)
  return apps.first{$0.bundleID==saved} ?? apps.first ?? finder
 }
 static func remember(_ app:FolderApp){guard !isExportingDesign else{return};UserDefaults.standard.set(app.bundleID,forKey:key)}

 /// Otevře složku; Obsidian umí jen trezory, `file` je Markdown vybrané relace.
 static func open(_ folder:URL,file:URL?,in app:FolderApp,fail:@escaping(String)->Void) {
  do{try fm.createDirectory(at:folder,withIntermediateDirectories:true)}catch{fail(error.localizedDescription);return}
  if app.bundleID==obsidian{openInObsidian(folder,file:file,fail:fail);return}
  guard let appURL=app.url else{fail(LF("Aplikace %@ není nainstalovaná.",app.name));return}
  NSWorkspace.shared.open([folder],withApplicationAt:appURL,configuration:NSWorkspace.OpenConfiguration()){_,error in
   if let error{DispatchQueue.main.async{fail(error.localizedDescription)}}
  }
 }

 /// Trezory Obsidianu z jeho konfigurace (`id` → cesta).
 static func obsidianVaults()->[(id:String,path:String)] {
  let config=fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/obsidian/obsidian.json")
  guard let data=try? boundedData(config,max:2_000_000),let json=try? JSONSerialization.jsonObject(with:data) as? [String:Any],let vaults=json["vaults"] as? [String:Any] else{return []}
  return vaults.compactMap{id,value in ((value as? [String:Any])?["path"] as? String).map{(id,$0)}}
 }
 /// Nejbližší trezor, ve kterém složka leží.
 static func obsidianVault(containing folder:URL,vaults:[(id:String,path:String)]=obsidianVaults())->String? {
  let target=folder.standardizedFileURL.resolvingSymlinksInPath().path
  return vaults.compactMap{vault->(String,Int)? in
   let root=URL(fileURLWithPath:vault.path).standardizedFileURL.resolvingSymlinksInPath().path
   return target==root || target.hasPrefix(root+"/") ? (vault.id,root.count):nil
  }.max{$0.1<$1.1}?.0
 }
 static func openInObsidian(_ folder:URL,file:URL?,fail:@escaping(String)->Void) {
  guard let vault=obsidianVault(containing:folder) else{askObsidianVault(folder);return}
  var components=URLComponents();components.scheme="obsidian";components.host="open"
  // Vybraná relace otevře rovnou svůj soubor, jinak se otevře trezor.
  components.queryItems=file.map{[URLQueryItem(name:"path",value:$0.path)]} ?? [URLQueryItem(name:"vault",value:vault)]
  guard let url=components.url,NSWorkspace.shared.open(url) else{fail(L("Obsidian se nepodařilo otevřít."));return}
 }
 /// Složka mimo trezor: Obsidian ji neotevře odkazem, uživatel ji přidá jako trezor sám.
 static func askObsidianVault(_ folder:URL) {
  let alert=NSAlert();alert.messageText=L("Složka není v žádném trezoru Obsidianu")
  alert.informativeText=LF("V Obsidianu zvol „Open folder as vault“ a vyber složku:\n%@\n\nCestu zkopírujeme do schránky.",(folder.path as NSString).abbreviatingWithTildeInPath)
  alert.addButton(withTitle:L("Otevřít Obsidian"));alert.addButton(withTitle:L("Zrušit"))
  alert.window.level = .modalPanel
  guard alert.runModal() == .alertFirstButtonReturn else{return}
  NSPasteboard.general.clearContents();NSPasteboard.general.setString(folder.path,forType:.string)
  if let app=NSWorkspace.shared.urlForApplication(withBundleIdentifier:obsidian){NSWorkspace.shared.openApplication(at:app,configuration:NSWorkspace.OpenConfiguration())}
 }
}

/// Tlačítko s barevnou ikonou aplikace (AppButton by ikonu přebarvil).
final class AppIconButton:AppButton {
 override func draw(_ dirtyRect:NSRect){
  if hovered || isHighlighted{AppPalette.raised.withAlphaComponent(isHighlighted ? 0.6:1).setFill();NSBezierPath(roundedRect:bounds.insetBy(dx:0.5,dy:0.5),xRadius:8,yRadius:8).fill()}
  image?.draw(in:NSRect(x:bounds.midX-8,y:bounds.midY-8,width:16,height:16),from:.zero,operation:.sourceOver,fraction:isEnabled ? 1:0.4,respectFlipped:true,hints:nil)
  if window?.firstResponder === self{AppPalette.accent.setStroke();let focus=NSBezierPath(roundedRect:bounds.insetBy(dx:2,dy:2),xRadius:6,yRadius:6);focus.lineWidth=1.5;focus.stroke()}
 }
}

/// Seznam návrhů pod polem názvu; okno nepřebírá fokus, psaní zůstává v poli.
final class SuggestionList:NSObject,NSTableViewDataSource,NSTableViewDelegate {
 private var panel:NSPanel?;private let table=NSTableView();private let scroll=NSScrollView()
 private(set) var items:[String]=[]
 var onPick:((String)->Void)?
 var isVisible:Bool{panel?.isVisible==true}
 var selected:String?{items.indices.contains(table.selectedRow) ? items[table.selectedRow]:nil}
 static let rowHeight:CGFloat=26

 func show(_ items:[String],below field:NSView) {
  guard !items.isEmpty,let parent=field.window else{hide();return}
  self.items=items
  let panel=self.panel ?? makePanel();self.panel=panel
  table.reloadData();table.deselectAll(nil)
  let height=CGFloat(min(items.count,6))*Self.rowHeight+8
  let frame=parent.convertToScreen(field.convert(field.bounds,to:nil))
  panel.setFrame(NSRect(x:frame.minX,y:frame.minY-height-2,width:min(frame.width,420),height:height),display:true)
  if panel.parent == nil{parent.addChildWindow(panel,ordered:.above)}
  panel.level=parent.level;panel.orderFront(nil)
 }
 func hide(){if let panel{panel.parent?.removeChildWindow(panel);panel.orderOut(nil)};items=[]}
 func move(_ delta:Int) {
  guard !items.isEmpty else{return}
  let row=table.selectedRow<0 ? (delta>0 ? 0:items.count-1):max(0,min(items.count-1,table.selectedRow+delta))
  table.selectRowIndexes(IndexSet(integer:row),byExtendingSelection:false);table.scrollRowToVisible(row)
 }
 private func makePanel()->NSPanel {
  let panel=NSPanel(contentRect:.zero,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
  panel.isFloatingPanel=true;panel.hasShadow=true;panel.backgroundColor = .clear;panel.isOpaque=false;panel.becomesKeyOnlyIfNeeded=true
  let surface=DesignSurface(frame:.zero,fill:AppPalette.paper,radius:8);surface.autoresizingMask=[.width,.height];panel.contentView=surface
  table.addTableColumn(NSTableColumn(identifier:.init("title")));table.headerView=nil;table.rowHeight=Self.rowHeight;table.backgroundColor = .clear
  table.intercellSpacing=NSSize(width:0,height:0);table.style = .plain;table.dataSource=self;table.delegate=self;table.target=self;table.action=#selector(clicked);table.refusesFirstResponder=true
  scroll.documentView=table;scroll.drawsBackground=false;scroll.hasVerticalScroller=true;scroll.autohidesScrollers=true;scroll.frame=surface.bounds.insetBy(dx:4,dy:4);scroll.autoresizingMask=[.width,.height];surface.addSubview(scroll)
  return panel
 }
 @objc private func clicked(){if let title=items.indices.contains(table.clickedRow) ? items[table.clickedRow]:nil{onPick?(title)}}
 func numberOfRows(in tableView:NSTableView)->Int{items.count}
 func tableView(_ tableView:NSTableView,viewFor tableColumn:NSTableColumn?,row:Int)->NSView? {
  let label=designLabel(items[row],NSRect(x:0,y:0,width:tableView.bounds.width,height:Self.rowHeight),size:13)
  label.setAccessibilityLabel(items[row]);return label
 }
}

/// Porovnání názvů relací bez ohledu na velikost písmen, diakritiku a okrajové mezery.
func sessionTitleKey(_ value:String)->String{value.trimmingCharacters(in:.whitespacesAndNewlines).folding(options:[.caseInsensitive,.diacriticInsensitive,.widthInsensitive],locale:nil)}

/// Název relace bez zadaného názvu: výchozí název a čas, aby se relace nepletly.
func timestampedSessionTitle(_ base:String,at date:Date=Date())->String {
 let format=DateFormatter();format.locale=Locale(identifier:Locale.preferredLanguages.first ?? "en");format.setLocalizedDateFormatFromTemplate("dMHHmm")
 return base+" · "+format.string(from:date)
}
