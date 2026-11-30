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
  // Chybějící složku nevytváříme, uložení ji pak řeší vlastním dialogem.
  var isDirectory:ObjCBool=false
  guard fm.fileExists(atPath:folder.path,isDirectory:&isDirectory),isDirectory.boolValue else{fail(L("Složku se nepodařilo otevřít: ")+folder.path);return}
  if app.bundleID==obsidian{openInObsidian(folder,file:file.flatMap{fm.fileExists(atPath:$0.path) ? $0:nil},fail:fail);return}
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
 static func obsidianVault(containing folder:URL,vaults:[(id:String,path:String)]=obsidianVaults())->(id:String,root:String)? {
  let target=resolvedPath(folder)
  return vaults.compactMap{vault->(id:String,root:String)? in
   let root=resolvedPath(URL(fileURLWithPath:vault.path))
   return target==root || target.hasPrefix(root+"/") ? (vault.id,root):nil
  }.max{$0.root.count<$1.root.count}
 }
 static func resolvedPath(_ url:URL)->String{url.standardizedFileURL.resolvingSymlinksInPath().path}
 /// Hodnota parametru odkazu Obsidianu v NFC: kóduje se vše kromě nevyhrazených znaků, i lomítko.
 static func uriValue(_ value:String)->String{value.precomposedStringWithCanonicalMapping.addingPercentEncoding(withAllowedCharacters:CharacterSet(charactersIn:"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? value}
 /// Odkaz na trezor; se souborem uvnitř trezoru otevře rovnou ten soubor.
 static func obsidianURL(vault:(id:String,root:String),file:URL?)->URL? {
  var query="vault="+uriValue(vault.id)
  if let file{let path=resolvedPath(file);if path.hasPrefix(vault.root+"/"){query+="&file="+uriValue(String(path.dropFirst(vault.root.count+1)))}}
  return URL(string:"obsidian://open?"+query)
 }
 static func openInObsidian(_ folder:URL,file:URL?,fail:@escaping(String)->Void) {
  guard let vault=obsidianVault(containing:folder) else{askObsidianVault(folder);return}
  guard let url=obsidianURL(vault:vault,file:file),NSWorkspace.shared.open(url) else{fail(L("Obsidian se nepodařilo otevřít."));return}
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

/// Tlačítko s barevnou ikonou aplikace a názvem (AppButton by ikonu přebarvil).
final class AppIconButton:AppButton {
 override func draw(_ dirtyRect:NSRect){
  if hovered || isHighlighted{NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.12:0.06).setFill();NSBezierPath(roundedRect:bounds.insetBy(dx:0.5,dy:0.5),xRadius:8,yRadius:8).fill()}
  let x=title.isEmpty ? bounds.midX-8:14
  image?.draw(in:NSRect(x:x,y:bounds.midY-8,width:16,height:16),from:.zero,operation:.sourceOver,fraction:isEnabled ? 1:0.4,respectFlipped:true,hints:nil)
  if !title.isEmpty {
   let paragraph=NSMutableParagraphStyle();paragraph.lineBreakMode = .byTruncatingTail
   let attrs:[NSAttributedString.Key:Any]=[.font:NSFont.systemFont(ofSize:13,weight:.medium),.foregroundColor:isEnabled ? AppPalette.text:NSColor.tertiaryLabelColor,.paragraphStyle:paragraph]
   let height=(title as NSString).size(withAttributes:attrs).height
   (title as NSString).draw(in:NSRect(x:x+23,y:bounds.midY-height/2,width:max(0,bounds.width-x-23-8),height:height),withAttributes:attrs)
  }
  if window?.firstResponder === self{AppPalette.accent.setStroke();let focus=NSBezierPath(roundedRect:bounds.insetBy(dx:2,dy:2),xRadius:6,yRadius:6);focus.lineWidth=1.5;focus.stroke()}
 }
}

/// Seznam návrhů pod polem názvu; okno nepřebírá fokus, psaní zůstává v poli.
final class SuggestionList:NSObject,NSTableViewDataSource,NSTableViewDelegate {
 private var panel:NSPanel?;private let table=NSTableView();private let scroll=NSScrollView()
 private(set) var items:[(title:String,detail:String?)]=[]
 var onPick:((Int)->Void)?
 var isVisible:Bool{panel?.isVisible==true}
 var window:NSWindow?{panel}
 var selected:Int?{items.indices.contains(table.selectedRow) ? table.selectedRow:nil}
 static let rowHeight:CGFloat=26

 func show(_ items:[(title:String,detail:String?)],below field:NSView) {
  guard !items.isEmpty,let parent=field.window else{hide();return}
  self.items=items
  let panel=self.panel ?? makePanel();self.panel=panel
  table.reloadData();table.deselectAll(nil)
  let height=CGFloat(min(items.count,6))*Self.rowHeight+8
  let frame=parent.convertToScreen(field.convert(field.bounds,to:nil))
  panel.setFrame(NSRect(x:frame.minX,y:frame.minY-height-2,width:min(frame.width,480),height:height),display:false)
  // Sloupec přes celou šířku, jinak má nulovou šířku a řádky jsou prázdné.
  panel.appearance=parent.effectiveAppearance
  scroll.frame=panel.contentView!.bounds.insetBy(dx:4,dy:4)
  let width=scroll.contentSize.width;table.tableColumns.first?.width=width;table.frame.size.width=width
  table.reloadData();panel.displayIfNeeded()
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
  let column=NSTableColumn(identifier:.init("title"));column.resizingMask = .autoresizingMask;table.addTableColumn(column);table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle;table.headerView=nil;table.rowHeight=Self.rowHeight;table.backgroundColor = .clear
  table.intercellSpacing=NSSize(width:0,height:0);table.style = .plain;table.dataSource=self;table.delegate=self;table.target=self;table.action=#selector(clicked);table.refusesFirstResponder=true
  scroll.documentView=table;scroll.drawsBackground=false;scroll.hasVerticalScroller=true;scroll.autohidesScrollers=true;scroll.frame=surface.bounds.insetBy(dx:4,dy:4);scroll.autoresizingMask=[.width,.height];surface.addSubview(scroll)
  return panel
 }
 @objc private func clicked(){if items.indices.contains(table.clickedRow){onPick?(table.clickedRow)}}
 func numberOfRows(in tableView:NSTableView)->Int{items.count}
 func tableView(_ tableView:NSTableView,viewFor tableColumn:NSTableColumn?,row:Int)->NSView? {
  // Název a šedě umístění, ať jdou rozlišit stejnojmenné relace v různých podsložkách.
  let item=items[row],text=NSMutableAttributedString(string:item.title,attributes:[.font:NSFont.systemFont(ofSize:13),.foregroundColor:NSColor.labelColor])
  if let detail=item.detail,!detail.isEmpty{text.append(NSAttributedString(string:"  "+detail,attributes:[.font:NSFont.systemFont(ofSize:11),.foregroundColor:AppPalette.secondary]))}
  let label=designLabel(item.title,NSRect(x:0,y:0,width:tableView.bounds.width,height:Self.rowHeight),size:13);label.attributedStringValue=text
  label.setAccessibilityLabel([item.title,item.detail].compactMap{$0}.joined(separator:", "));return label
 }
}

/// Porovnání názvů relací bez ohledu na velikost písmen, diakritiku a okrajové mezery.
func sessionTitleKey(_ value:String)->String{value.trimmingCharacters(in:.whitespacesAndNewlines).folding(options:[.caseInsensitive,.diacriticInsensitive,.widthInsensitive],locale:nil)}

/// Název relace bez zadaného názvu: výchozí název a čas, aby se relace nepletly.
func timestampedSessionTitle(_ base:String,at date:Date=Date())->String {
 let format=DateFormatter();format.locale=Locale(identifier:Locale.preferredLanguages.first ?? "en");format.setLocalizedDateFormatFromTemplate("dMHHmm")
 return base+" · "+format.string(from:date)
}
