import AppKit
@testable import ScreenshotNoteKit

/// Štítky relace v Markdownu: formát jako web, vynechání řádku, čtení a místní relace.
@MainActor func sessionTagsTests() throws {
 // Pořadí jako webové compareTags: skupiny abecedně, bez skupiny na konci.
 assert(tagsMarkdown(["bug","stav:vyřešeno","oblast:ui","bug"])=="oblast:ui, stav:vyřešeno, bug")
 assert(tagsMarkdown(["čeština","cesta","déšť"])=="cesta, čeština, déšť")
 assert(validTagLabel(" Bug ")=="bug" && validTagLabel("stav:Vyřešeno")=="stav:vyřešeno")
 assert(validTagLabel("a:b:c")==nil && validTagLabel("dva slova")==nil && validTagLabel("a,b")==nil && validTagLabel("")==nil && validTagLabel(String(repeating:"x",count:41))==nil)
 assert(parseTagsValue("Bug,  stav:vyřešeno ,,špatný štítek")==["bug","stav:vyřešeno","špatný štítek"])
 // Vynechání řádku podle šablony: následující prázdný, jinak předchozí prázdný řádek.
 assert(templateWithoutTags(defaultMarkdownTemplate)==previousDefaultMarkdownTemplate)
 assert(templateWithoutTags("Tags: {tags}\n\n# {title}\n")=="# {title}\n")
 assert(templateWithoutTags("# {title}\n\n{text}\n\nTags: {tags}\n")=="# {title}\n\n{text}\n")
 assert(templateWithoutTags("A\nTags: {tags}\nB\n")=="A\nB\n")
 print("PASS: tag labels, web compareTags order and tag line removal rule")

 // Vykreslení a čtení vestavěné, předchozí i starší šablony.
 let tagged=renderSessionTemplate(defaultMarkdownTemplate,title:"T",screenshots:"![Screenshot 1](<assets/a.png>)",text:"X",tags:["bug","stav:vyřešeno"])
 assert(tagged=="# T\n\nTags: stav:vyřešeno, bug\n\n# Screenshots\n\n![Screenshot 1](<assets/a.png>)\n\n# Description\n\nX\n",tagged)
 let bare=renderSessionTemplate(defaultMarkdownTemplate,title:"T",screenshots:"![Screenshot 1](<assets/a.png>)",text:"X")
 assert(bare==renderSessionTemplate(previousDefaultMarkdownTemplate,title:"T",screenshots:"![Screenshot 1](<assets/a.png>)",text:"X") && !bare.contains("Tags:"))
 assert(renderSessionTemplate(previousDefaultMarkdownTemplate,title:"T",screenshots:"S",text:"X",tags:["bug"]).contains("\n\nTags: bug\n\n"))
 for template in [defaultMarkdownTemplate,previousDefaultMarkdownTemplate] {
  assert(parsedSession(template,tagged)?.4==["stav:vyřešeno","bug"] && parsedSession(template,tagged)?.0=="T")
  assert(parsedSession(template,bare)?.4==[] && parsedSession(template,bare)?.1=="X")
 }
 assert(parsedSession(legacyDefaultMarkdownTemplate,bare)?.4==[])
 // Vlastní šablona se štítky uprostřed odstavce.
 let custom="## {title}\nŠtítky: {tags}\n{text}\n\n{screenshots}\n"
 let customBody=renderSessionTemplate(custom,title:"C",screenshots:"![Screenshot 1](<assets/a.png>)",text:"Y",tags:["a"])
 assert(customBody=="## C\nŠtítky: a\nY\n\n![Screenshot 1](<assets/a.png>)\n" && parsedSession(custom,customBody)?.4==["a"])
 let customBare=renderSessionTemplate(custom,title:"C",screenshots:"![Screenshot 1](<assets/a.png>)",text:"Y")
 assert(customBare=="## C\nY\n\n![Screenshot 1](<assets/a.png>)\n" && parsedSession(custom,customBare)?.1=="Y")
 print("PASS: {tags} renders sorted, omitted line without tags, old built-in template aliased, parse with and without tag line")

 // Cloudová relace: štítky ze serveru, neplatné se vynechají, bez štítků se otisk nemění.
 var note=RemoteNote(id:UUID(),title:"T",comment:"",template:previousDefaultMarkdownTemplate,captions:["A"],images:[.init(index:1,path:"/1")])
 assert(!String(data:try! JSONEncoder().encode(note),encoding:.utf8)!.contains("tags"))
 assert(!cloudSessionBody(note,images:["S-1.png"]).contains("Tags:"))
 note.tags=["bug","stav:vyřešeno","zlý\n# nadpis"]
 assert(cloudSessionBody(note,images:["S-1.png"]).hasPrefix("# T\n\nTags: stav:vyřešeno, bug\n\n# Screenshots\n"))
 print("PASS: cloud session body renders server tags, drops invalid labels, unchanged encoding without tags")

 // Místní relace: štítky jdou z .md do indexu, znovuotevření je zachová a ruční změna přežije přegenerování.
 let root=fm.temporaryDirectory.appendingPathComponent("sn-tags-"+UUID().uuidString)
 try fm.createDirectory(at:root,withIntermediateDirectories:true);defer{try? fm.removeItem(at:root)}
 let previousIndex=SessionIndex.shared;SessionIndex.shared=SessionIndex(file:root.appendingPathComponent("index.json"));defer{SessionIndex.shared=previousIndex}
 let capture=root.appendingPathComponent("capture");try fm.createDirectory(at:capture,withIntermediateDirectories:true)
 for combined in [false,true] {
  let topic=Topic(id:"tags",name:"Štítky",detail:"",folder:root.appendingPathComponent(combined ? "combined":"separate").path,combined:combined,combinedFile:"All.md")
  for title in ["První","Druhá"] {
   try Data([1]).write(to:capture.appendingPathComponent("s.png"))
   var draft=Draft(images:["s.png"],comment:title+" text",title:title,topic:topic);if title=="První"{draft.tags=["bug","stav:nový"]}
   try finishSession(draft,root:capture)
  }
  var sessions=try previousSessions(for:topic)
  guard let first=sessions.first(where:{$0.title=="První"}),let second=sessions.first(where:{$0.title=="Druhá"}) else{assertionFailure("sessions");return}
  assert(first.tags==["stav:nový","bug"] && second.tags==[])
  assert(SessionIndex.shared.all.first{$0.id==first.target.session}?.tags==["stav:nový","bug"])
  let file=URL(fileURLWithPath:first.target.path)
  assert(try! String(contentsOf:file,encoding:.utf8).contains("# První\n\nTags: stav:nový, bug\n\n# Screenshots"))
  // Znovuotevření a uložení štítky nesmaže.
  let draft=try workingDraft(from:first,topic:topic,root:capture);assert(draft.tags==["stav:nový","bug"])
  try finishSession(draft,root:capture)
  assert(try! String(contentsOf:file,encoding:.utf8).contains("Tags: stav:nový, bug\n"))
  // Ruční změna řádku štítků (třeba lokální Claude) se přečte a přegenerování ji zachová.
  let edited=try String(contentsOf:file,encoding:.utf8).replacingOccurrences(of:"Tags: stav:nový, bug",with:"Tags: hotovo, stav:vyřešeno")
  try edited.write(to:file,atomically:true,encoding:.utf8)
  sessions=try previousSessions(for:topic)
  assert(sessions.first{$0.title=="První"}?.tags==["hotovo","stav:vyřešeno"])
  var changed=topic;changed.markdownTemplate="## {title}\n\n{tags}\n\n{text}\n\n{screenshots}\n"
  let result=rerenderFolder(changed,previous:topic),text=try String(contentsOf:file,encoding:.utf8)
  assert(result.updated==2 && result.edited==0,"\(result)")
  assert(text.contains("## První\n\nstav:vyřešeno, hotovo\n\nPrvní text") && (!combined || text.contains("## Druhá\n\nDruhá text")),text)
  assert(SessionIndex.shared.all.first{$0.id==first.target.session}?.tags==["stav:vyřešeno","hotovo"])
  // Jiná ruční úprava dál vede na _template.
  try (text+"\nPoznámka\n").write(to:file,atomically:true,encoding:.utf8)
  var again=changed;again.markdownTemplate=defaultMarkdownTemplate
  assert(rerenderFolder(again,previous:changed).edited>=1)
 }
 print("PASS: local sessions keep tags from .md in separate and combined files, reopen and re-render keep hand-edited tags")
}
