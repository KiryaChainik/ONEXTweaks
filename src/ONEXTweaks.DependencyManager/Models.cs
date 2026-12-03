// SPDX-License-Identifier: AGPL-3.0-only
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Web.Script.Serialization;
namespace ONEXTweaks.DependencyManager
{
 internal static class Models
 {
  internal static void Run(string file)
  {
   int checks=0;Action<bool,string> check=(ok,why)=>{checks++;if(!ok)throw new InvalidOperationException(why);};
   Action<Action> reject=action=>{bool caught=false;try{action();}catch(InvalidOperationException){caught=true;}check(caught,"Unsafe update accepted");};
   var pawn=Policy.Definitions.Single(x=>x.Id=="pawnio");var usb=Policy.Definitions.Single(x=>x.Id=="usbip");var hide=Policy.Definitions.Single(x=>x.Id=="hidhide");
   check(Policy.Compare("1.5.230","v1.5.230.0")=="Up to date","Equivalent release versions differ");
   check(Policy.Compare("2.2.0.0","2.2.0")=="Up to date","Trailing zero mismatch");
   check(Policy.Compare("2.1","2.2.0")=="New version detected","New release not detected");
   check(Policy.Compare(null,"2.2.0")=="Not installed","Missing install misreported");
   check(Policy.Compare("2.3.0","2.2.0")=="Up to date","Installed newer version would downgrade");
   foreach(string invalid in new[]{"v2.2.0-beta","latest","2.2.0.exe","", "2.2.0.1.2"})reject(()=>Policy.VersionOf(invalid));
   check(Policy.AssetAllowed(usb,"USBip-0.9.8.1-x64.exe","https://github.com/vadimgrn/usbip-win2/releases/download/v.0.9.8.1/USBip-0.9.8.1-x64.exe",26083632),"Official x64 asset rejected");
   check(!Policy.AssetAllowed(usb,"USBip-0.9.8.1-arm64.exe","https://github.com/vadimgrn/usbip-win2/releases/download/v.0.9.8.1/USBip-0.9.8.1-arm64.exe",26083632),"ARM installer accepted");
   foreach(string url in new[]{"http://github.com/vadimgrn/usbip-win2/releases/download/v.0.9.8.1/USBip-0.9.8.1-x64.exe","https://github.com.evil.test/vadimgrn/usbip-win2/releases/download/v.0.9.8.1/USBip-0.9.8.1-x64.exe","https://github.com/other/repo/releases/download/v.0.9.8.1/USBip-0.9.8.1-x64.exe"})
    check(!Policy.AssetAllowed(usb,"USBip-0.9.8.1-x64.exe",url,26083632),"Unofficial source accepted");
   check(!Policy.AssetAllowed(pawn,"PawnIO_setup.exe","https://github.com/namazso/PawnIO.Setup/releases/download/2.2.0/PawnIO_setup.exe",151L*1024*1024),"Oversized asset accepted");
   check(!Policy.RedirectAllowed(new Uri("https://example.invalid/file.exe")),"Foreign download redirect accepted");
   check(!Policy.RedirectAllowed(new Uri("http://release-assets.githubusercontent.com/file")),"Insecure redirect accepted");
   check(Policy.RedirectAllowed(new Uri("https://release-assets.githubusercontent.com/file")),"Official asset host rejected");
   reject(()=>Policy.CanInstall(usb,"0.9.8.1","0.10.0",false));
   reject(()=>Policy.CanInstall(pawn,"2.2.0","3.0.0",false));
   reject(()=>Policy.CanInstall(hide,"1.5.230","1.5.231",true));
   reject(()=>Policy.CanInstall(pawn,"2.2.0","2.2.0",false));
   reject(()=>Policy.CanInstall(pawn,"2.3.0","2.2.0",false));
   reject(()=>Policy.CanInstall(Policy.Definitions.Single(x=>x.Id=="viiper"),"0.9.0","0.9.1",false));
   Policy.CanInstall(hide,"1.5.230","1.5.231",false);check(true,"Compatible update rejected");
   Policy.CanInstall(pawn,null,"2.2.0",false);check(true,"Compatible fresh install rejected");
   CheckReleaseSelection(pawn,check,reject);
   CheckViiperPaths(check);
   check(VendorProviders.MatchesInstalled("inteldsa","Intel Driver && Support Assistant"),"Intel DSA inventory match failed");
   check(!VendorProviders.MatchesInstalled("inteldsa","Intel Computing Improvement Program"),"Telemetry package misidentified as DSA");
   check(VendorProviders.MatchesInstalled("onexconsole","OneXConsole"),"ONEXConsole inventory match failed");
   check(!VendorProviders.MatchesInstalled("unknown","RivaTuner Statistics Server"),"Unknown component matched RTSS");
   check(new Uri(VendorProviders.IntelSource(false)).Host=="dsadata.intel.com","Missing DSA does not offer official prerequisite");
   check(new Uri(VendorProviders.IntelSource(true)).AbsolutePath.EndsWith("/detect.html",StringComparison.Ordinal),"Installed DSA does not open driver check");
   check(new Uri(VendorProviders.OnexSource).Host=="onexplayerstore.com","OEM source is not official");
   check(VendorProviders.SupportsOnex3("ONEXPLAYER 3")&&VendorProviders.SupportsOnex3("Gi78P"),"Supported OEM model not recognised");
   check(!VendorProviders.SupportsOnex3("ONEXPLAYER 3 other")&&!VendorProviders.SupportsOnex3("ONEXPLAYER X1")&&!VendorProviders.SupportsOnex3(null),"A different/unknown model selected ONEXPLAYER3 drivers");
   check(new Uri(VendorProviders.Onex3Pack).Host=="drive.google.com"&&new Uri(VendorProviders.Onex3Pack).AbsolutePath=="/file/d/197i2xoRkOVQjRfURqhbAprVZKd6WC_oV/view","OEM model pack source changed");
   Program.Atomic(file,new JavaScriptSerializer().Serialize(new{passed=true,checks,modelOnly=true,installerExecuted=false,driverChanges=0,physicalOwnerInputTested=false}));
  }
  private static void CheckReleaseSelection(Definition pawn,Action<bool,string> check,Action<Action> reject)
  {
   const string tag="2.2.0",name="PawnIO_setup.exe",url="https://github.com/namazso/PawnIO.Setup/releases/download/2.2.0/PawnIO_setup.exe";
   // Model bytes are 4096 zeroes. No installer is downloaded or run.
   const string digest="sha256:ad7facb2586fc6e966c004d7d1d16b024f5805ff7cb47c7a85dabd8b48892ca7";
   var asset=new ReleaseAsset(1,name,url,4096,digest);
   var release=new OfficialRelease(pawn,tag,null,new[]{asset});
   var displayed=new Row{current="2.1.0"};
   Program.ShowRelease(pawn,displayed,release);
   var json=new JavaScriptSerializer();
   displayed=json.Deserialize<Row>(json.Serialize(displayed));
   check(displayed.canUpdate&&release.ConfirmSelection(tag,displayed)==asset,"Matching official selection rejected");
   reject(()=>release.ConfirmSelection("2.1.1",displayed));
   displayed.assetId=2;reject(()=>release.ConfirmSelection(tag,displayed));displayed.assetId=asset.Id;
   displayed.assetId=0;reject(()=>release.ConfirmSelection(tag,displayed));displayed.assetId=asset.Id;
   displayed.latest="2.1.1";reject(()=>release.ConfirmSelection(tag,displayed));displayed.latest=tag;
   displayed.asset="";reject(()=>release.ConfirmSelection(tag,displayed));displayed.asset=name;
   displayed.url="";reject(()=>release.ConfirmSelection(tag,displayed));displayed.url=url;
   displayed.size++;reject(()=>release.ConfirmSelection(tag,displayed));displayed.size=asset.Size;
   displayed.digest="sha256:"+new string('f',64);reject(()=>release.ConfirmSelection(tag,displayed));displayed.digest=digest;
   var differentTag=new ReleaseAsset(asset.Id,name,url.Replace(tag,"2.1.0"),asset.Size,digest);
   var missingId=new ReleaseAsset(0,name,url,asset.Size,digest);
   foreach(var candidates in new[]{new ReleaseAsset[0],new[]{asset,asset},new[]{differentTag},new[]{missingId}}){
    Program.ShowRelease(pawn,displayed,release);
    var changed=new OfficialRelease(pawn,tag,null,candidates);
    reject(()=>changed.ConfirmSelection(tag,displayed));
    Program.ShowRelease(pawn,displayed,changed);
    check(!displayed.canUpdate&&displayed.assetId==0&&displayed.asset==null&&displayed.url==null&&displayed.size==0&&displayed.digest==null,"Unavailable package retained a prior selection");
   }
   foreach(string invalid in new[]{null,"",digest.Substring(7),digest.Substring(0,digest.Length-1),digest+"0",digest+"\n",digest.Replace('7','g')}){
    var invalidRelease=new OfficialRelease(pawn,tag,null,new[]{new ReleaseAsset(asset.Id,name,url,asset.Size,invalid)});
    Program.ShowRelease(pawn,displayed,invalidRelease);
    check(!displayed.canUpdate,"A package without a SHA-256 digest was offered");
    reject(()=>invalidRelease.ConfirmSelection(tag,displayed));
   }
   string file=Path.GetTempFileName();
   try{
    File.WriteAllBytes(file,new byte[4096]);
    using(var held=new FileStream(file,FileMode.Open,FileAccess.Read,FileShare.Read)){
     check("sha256:"+Program.VerifyBytes(held,asset).ToLowerInvariant()==digest,"Expected contents rejected");
     var differentDigest=new ReleaseAsset(asset.Id,name,url,asset.Size,"sha256:"+new string('f',64));
     reject(()=>Program.VerifyBytes(held,differentDigest));
     var differentSize=new ReleaseAsset(asset.Id,name,url,asset.Size+1,digest);
     reject(()=>Program.VerifyBytes(held,differentSize));
    }
   }finally{File.Delete(file);}
  }
  private static void CheckViiperPaths(Action<bool,string> check)
  {
   string temp=Path.Combine(Path.GetTempPath(),Guid.NewGuid().ToString("N"));
   string product=Path.Combine(temp,"ONEXTweaks"),dev=Path.Combine(temp,"dev");
   string installed=Path.Combine(product,"WidgetBridge","libVIIPER.dll");
   string development=Path.Combine(dev,@"project\src\ONEXTweaks.WidgetBridge\bin\Release\net10.0-windows\libVIIPER.dll");
   check(Program.ViiperPath(product,dev,true)==installed,"Missing installed library fell back to development");
   check(Program.ViiperPath(product,dev,false)==development,"Development library path changed");
   Directory.CreateDirectory(product);
   try{check(Program.ViiperPath(product,dev,false)==development,"An installed copy displaced the development library");}
   finally{Directory.Delete(product);Directory.Delete(temp);}
  }
 }
}
