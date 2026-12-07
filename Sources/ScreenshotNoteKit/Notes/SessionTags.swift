import Foundation

// Štítky relace v Markdownu; formát a pořadí stejné jako web (lib/tag-model.ts).
let maxTagPart=40
private let tagLetters="ßàáâãäåæçèéêëìíîïðñòóôõöøùúûüýþÿāăąćĉċčďđēĕėęěĝğġģĥħĩīĭįıĳĵķĺļľŀłńņňŋōŏőœŕŗřśŝşšţťŧũūŭůűųŵŷźżž"
private let tagPartExpression=try! NSRegularExpression(pattern:"^[a-z0-9._"+NSRegularExpression.escapedPattern(for:tagLetters)+"-]{1,\(maxTagPart)}$")

func normalizeTagLabel(_ value:String)->String{value.trimmingCharacters(in:.whitespacesAndNewlines).precomposedStringWithCanonicalMapping.lowercased()}

/// Platný popisek v normalizované podobě (`skupina:hodnota` nebo `hodnota`), jinak nil.
func validTagLabel(_ value:String)->String? {
 let clean=normalizeTagLabel(value)
 guard !clean.isEmpty,clean.count<=maxTagPart*2+1 else{return nil}
 let parts=clean.components(separatedBy:":")
 guard parts.count<=2,parts.allSatisfy({tagPartExpression.firstMatch(in:$0,range:NSRange(location:0,length:($0 as NSString).length)) != nil}) else{return nil}
 return clean
}

private let tagCollation=Locale(identifier:"en")
/// Pořadí jako webové compareTags: skupiny abecedně, bez skupiny na konci.
func compareTagLabels(_ a:String,_ b:String)->Bool {
 func split(_ label:String)->(String?,String){let parts=label.components(separatedBy:":");return parts.count==2 ? (parts[0],parts[1]):(nil,label)}
 let (ga,na)=split(a),(gb,nb)=split(b)
 if ga != gb {
  guard let ga else{return false};guard let gb else{return true}
  return ga.compare(gb,locale:tagCollation) == .orderedAscending
 }
 let order=na.compare(nb,locale:tagCollation)
 // Shodné podle jazyka (např. ĳ a ij) se řadí podle kódových bodů, aby výstup byl stálý.
 return order == .orderedSame ? a<b:order == .orderedAscending
}
func sortedTags(_ tags:[String])->[String]{Array(Set(tags)).sorted(by:compareTagLabels)}
/// Hodnota pro {tags}: seřazené popisky oddělené čárkou a mezerou.
func tagsMarkdown(_ tags:[String])->String{sortedTags(tags).joined(separator:", ")}

/// Popisky z řádku {tags}; prázdné části se vynechají, neplatné zůstávají beze změny.
func parseTagsValue(_ value:String)->[String] {
 value.components(separatedBy:",").map{$0.trimmingCharacters(in:.whitespaces)}.filter{!$0.isEmpty}.map{validTagLabel($0) ?? $0}
}

private let sessionVariableExpression=try! NSRegularExpression(pattern:"\\{(?:title|screenshots|text|comments|author|context|issues)\\}")
/// Řádek s {tags} nenese jinou proměnnou relace (jako webové validTagLines).
func validTagLines(_ template:String)->Bool {
 template.components(separatedBy:"\n").allSatisfy{!$0.contains("{tags}") || sessionVariableExpression.firstMatch(in:$0,range:NSRange(location:0,length:($0 as NSString).length))==nil}
}
/// Šablona bez řádků s {tags}: s řádkem zmizí následující prázdný, jinak předchozí prázdný (jako webové dropTagLines, včetně bloků a \\r\\n).
func templateWithoutTags(_ template:String)->String {
 guard template.contains("{tags}") else{return template}
 // Řádky i se znakem konce řádku; prázdný řádek je právě "\n" nebo "\r\n".
 func blank(_ line:String)->Bool{line.unicodeScalars.elementsEqual("\n".unicodeScalars) || line.unicodeScalars.elementsEqual("\r\n".unicodeScalars)}
 var lines:[String]=[],current=""
 for scalar in template.unicodeScalars{current.unicodeScalars.append(scalar);if scalar=="\n"{lines.append(current);current=""}}
 if !current.isEmpty{lines.append(current)}
 var i=0
 while i<lines.count {
  guard lines[i].contains("{tags}") else{i+=1;continue}
  // Řádek s jinou proměnnou zůstane, zmizí z něj jen {tags}.
  if !validTagLines(lines[i]){lines[i]=lines[i].replacingOccurrences(of:"{tags}",with:"");i+=1;continue}
  // Souvislý blok řádků se štítky se bere jako jeden řádek.
  var end=i+1;while end<lines.count,lines[end].contains("{tags}"),validTagLines(lines[end]){end+=1}
  lines.removeSubrange(i..<end)
  if i<lines.count,blank(lines[i]){lines.remove(at:i)}
  else if i>0,blank(lines[i-1]){lines.remove(at:i-1);i-=1}
 }
 return lines.joined()
}

/// Dřívější vestavěná šablona (s {comments}, bez štítků) se vykresluje a čte jako současná.
func effectiveSessionTemplate(_ template:String)->String{template==previousDefaultMarkdownTemplate ? defaultMarkdownTemplate:template}
/// Vestavěná šablona tak, jak ji vrací API (webové compatibleSessionTemplate).
func compatibleSessionTemplate(_ template:String)->String{template==defaultMarkdownTemplate ? previousDefaultMarkdownTemplate:template}

/// Blok relace v souboru: rozsah v naposledy zapsaném textu, šablona a štítky, se kterými se zapsal.
struct TagBlock{var start:Int;var length:Int;var template:String;var tags:[String]}
/// Vrátí řádky štítků do zapsané podoby; vrací vrácený text, štítky v souboru a rozsahy bloků v upraveném textu.
/// Smazaný řádek se zkusí vrátit a ověří se přes verify (jeden za průchod); jinak nil.
func revertTagLines(_ text:String,blocks:[TagBlock],verify:((String)->Bool)?=nil)->(restored:String,tags:[[String]],ranges:[NSRange])? {
 var missing:(Int,Int,String)?
 if let result=revertTagLinesOnce(text,blocks:blocks,missing:&missing){return result}
 guard let verify,let (index,start,line)=missing else{return nil}
 // Řádek se zkusí vložit na začátek každého řádku bloku.
 let ns=text as NSString,end=min(ns.length,start+blocks[index].length)
 var starts=[start],at=start
 while at<end{let r=ns.range(of:"\n",range:NSRange(location:at,length:ns.length-at));if r.location==NSNotFound{break};at=r.location+1;if at<=end{starts.append(at)}}
 for position in starts {
  for insert in [line+"\n",line+"\n\n","\n"+line+"\n"] {
   let candidate=NSMutableString(string:text);candidate.insert(insert,at:position)
   guard var result=revertTagLines(candidate as String,blocks:blocks),verify(result.restored) else{continue}
   let k=(insert as NSString).length
   result.tags[index]=[];result.ranges[index].length-=k
   for j in result.ranges.indices where j>index{result.ranges[j].location-=k}
   return result
  }
 }
 return nil
}
private func revertTagLinesOnce(_ text:String,blocks:[TagBlock],missing:inout (Int,Int,String)?)->(restored:String,tags:[[String]],ranges:[NSRange])? {
 let output=NSMutableString(string:text);var tags:[[String]]=[],ranges:[NSRange]=[],shift=0
 for (index,block) in blocks.enumerated() {
  let lines=effectiveSessionTemplate(block.template).components(separatedBy:"\n").filter{$0.contains("{tags}") && validTagLines($0)}
  let parts=lines.first?.components(separatedBy:"{tags}") ?? []
  // Jen jeden řádek štítků s vlastním textem (např. „Tags: “); samostatné {tags} nejde spolehlivě poznat.
  guard lines.count==1,parts.count==2,!(parts[0]+parts[1]).trimmingCharacters(in:.whitespaces).isEmpty,
        let expression=try? NSRegularExpression(pattern:"(?m)^"+NSRegularExpression.escapedPattern(for:parts[0])+"([^\\n]*?)"+NSRegularExpression.escapedPattern(for:parts[1].replacingOccurrences(of:"\r",with:""))+"\\r?$") else {
   tags.append(block.tags);ranges.append(NSRange(location:block.start+shift,length:block.length));continue
  }
  let limit=min(output.length,block.start+block.length)
  let match=block.start<=output.length ? expression.firstMatch(in:output as String,range:NSRange(location:block.start,length:output.length-block.start)):nil
  guard let match,match.range.location<limit else {
   guard block.tags.isEmpty else{missing=(index,block.start+shift,parts[0]+tagsMarkdown(block.tags)+parts[1].replacingOccurrences(of:"\r",with:""));return nil}
   tags.append([]);ranges.append(NSRange(location:block.start+shift,length:block.length));continue
  }
  let found=sortedTags(parseTagsValue(output.substring(with:match.range(at:1)).replacingOccurrences(of:"\r",with:"")))
  let before=output.length
  if block.tags.isEmpty {
   // Blok byl bez štítků: řádek zmizí i s jedním sousedním prázdným řádkem jako při vykreslení.
   var remove=match.range
   let ns=output as NSString
   if NSMaxRange(remove)<ns.length,ns.character(at:NSMaxRange(remove))==10{remove.length+=1}
   output.deleteCharacters(in:remove)
   let at=remove.location,now=output as NSString
   if now.length>at,now.substring(from:at).hasPrefix("\n"){output.deleteCharacters(in:NSRange(location:at,length:1))}
   else if now.length>=at+2,now.substring(from:at).hasPrefix("\r\n"){output.deleteCharacters(in:NSRange(location:at,length:2))}
   else if at>=2,now.substring(to:at).hasSuffix("\n\n"){output.deleteCharacters(in:NSRange(location:at-1,length:1))}
   else if at>=4,now.substring(to:at).hasSuffix("\r\n\r\n"){output.deleteCharacters(in:NSRange(location:at-2,length:2))}
  } else {
   let line=(output.substring(with:match.range).hasSuffix("\r") ? "\r":"")
   output.replaceCharacters(in:match.range,with:parts[0]+tagsMarkdown(block.tags)+parts[1].replacingOccurrences(of:"\r",with:"")+line)
  }
  let delta=before-output.length
  tags.append(found);ranges.append(NSRange(location:block.start+shift,length:block.length+delta));shift+=delta
 }
 return (output as String,tags,ranges)
}
