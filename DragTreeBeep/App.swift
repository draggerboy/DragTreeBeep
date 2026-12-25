
import SwiftUI
import UIKit
import AVFoundation
import MWDATCore
import MWDATCamera
import MWDATInputs

@main
struct DragTreeBeepApp: App {
    init() { try? Wearables.configure() }
    var body: some Scene {
        WindowGroup {
            ContentView().onOpenURL { url in
                guard URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true else { return }
                Task { _ = try? await Wearables.shared.handleUrl(url) }
            }
        }
    }
}

struct Blob: Identifiable { let id=UUID(); var x:Double; var y:Double; var w:Double; var h:Double; var area:Int }

@MainActor
final class Model: ObservableObject {
    @Published var status="Not registered"
    @Published var frame:UIImage?
    @Published var blobs:[Blob]=[]
    @Published var litCount=0
    @Published var armed=false
    @Published var side:Int=UserDefaults.standard.integer(forKey:"side") { didSet{UserDefaults.standard.set(side,forKey:"side")} } // 0 left 1 right
    @Published var intervalMs:Double={let v=UserDefaults.standard.double(forKey:"intervalMs");return v>0 ? v:500}() { didSet{UserDefaults.standard.set(intervalMs,forKey:"intervalMs")} }
    @Published var offsetMs:Double=UserDefaults.standard.double(forKey:"offsetMs") { didSet{UserDefaults.standard.set(offsetMs,forKey:"offsetMs")} }
    @Published var lastErrorMs:Int?
    private var session:DeviceSession?
private var deviceSelector:AutoDeviceSelector?;private var lockX:Double?;private var lockMiss=0;var stackFound=false;var lockBlipped=false
    private var camera:Camera?
    private var tokens:[Any]=[]
    private var prevCount=0
    private var triggered=false
    private var zeroSince:Date?
    private var pending:DispatchWorkItem?
    private var t1:Date?; private var t2:Date?; private var predictedThird:Date?; private var fired=false
    private let audio=AVAudioEngine(); private let player=AVAudioPlayerNode()
    init(){
        Task{ for await s in Wearables.shared.registrationStateStream(){ status="\(s)" } }
        setupAudio()
    }
    func register(){ Task{ do{ try await Wearables.shared.startRegistration() }catch{ status="Register error: \(error)" } } }
    func start(){
        Task {do{
      status="Connecting..."
let w=Wearables.shared
if try await w.checkPermissionStatus(.camera) != .granted {
 guard try await w.requestPermission(.camera) == .granted else{status="Camera permission denied";return}
}
let selector=AutoDeviceSelector(wearables:w);deviceSelector=selector
status="Finding glasses..."
let deadline=Date().addingTimeInterval(15)
while selector.activeDevice == nil, Date() < deadline { try await Task.sleep(for:.milliseconds(50)) }
guard selector.activeDevice != nil else{status="Glasses not found";return}
let s=try w.createSession(deviceSelector:selector)
let states=s.stateStream(); try s.start()
for await st in states{ if st == .started{break} }

            let config=StreamConfiguration(videoCodec:.raw,resolution:.medium,frameRate:24)
            guard let cam=try s.addCamera(config:config) else{status="No camera";return}
            session=s;camera=cam
            do{
if let inputs=try s.addInputs(configuration:InputsConfiguration(consumeBack:false)){
tokens.append(inputs.errorPublisher.listen{e in Task{@MainActor in self.status="Inputs error: \(e)"}})
let events=inputs.events
tokens.append(Task{for await event in events{
if case .capture(_,_,_)=event{self.lockX=nil;self.lockMiss=0;self.lockBlipped=false;self.pending?.cancel();self.pending=nil;self.fired=false;self.triggered=false;self.prevCount=0;self.status="Lock reset - look at tree"}
}})
}
}catch{status="Inputs unavailable: \(error)"}
        tokens.append(cam.stream.statePublisher.listen { st in Task { @MainActor in self.status = "Stream: \(st)" } })
        tokens.append(cam.stream.errorPublisher.listen { e in Task { @MainActor in self.status = "Error: \(e.localizedDescription)" } })
        tokens.append(cam.stream.videoFramePublisher.listen { f in
            guard let img = f.makeUIImage() else { return }
            Task { @MainActor in self.process(img) }
        })
            cam.stream.start()
        }catch{status="Start error: \(error)"} }
    }
    func stop(){camera?.stop();session?.stop();camera=nil;session=nil;tokens=[];status="Stopped"}
    func process(_ img:UIImage){
        frame=img
        let found=detect(img)
        blobs=found; litCount=min(found.count,3)
        let now=Date()
       guard armed else{prevCount=litCount;lockBlipped=false;return}
if stackFound && !lockBlipped{lockBlipped=true;blip();status="Locked on tree"}
if litCount==0{
    if zeroSince==nil{zeroSince=now}
    if let z=zeroSince,now.timeIntervalSince(z)>0.6{
        pending?.cancel();pending=nil;t1=nil;t2=nil;predictedThird=nil;fired=false;triggered=false
    }
    prevCount=0;return
}
zeroSince=nil
if prevCount==0 && !fired && pending==nil{
    t1=now;predictedThird=now.addingTimeInterval(3*intervalMs/1000);scheduleBeep();status="Tree dropping"
}
prevCount=litCount
    }
    func scheduleBeep(){
        guard let pred=predictedThird,!fired else{return}
        pending?.cancel()
        let fireAt=pred.addingTimeInterval(offsetMs/1000)
        let wait=max(0,fireAt.timeIntervalSinceNow)
        let work=DispatchWorkItem{[weak self] in Task{@MainActor in self?.fired=true;self?.pending=nil;self?.beep()}}
        pending=work
        DispatchQueue.main.asyncAfter(deadline:.now()+wait,execute:work)
    }
    func detect(_ img:UIImage)->[Blob]{
        guard let cg=img.cgImage else{return[]}
        let W=240,H=427
        var px=[UInt8](repeating:0,count:W*H*4)
        guard let ctx=CGContext(data:&px,width:W,height:H,bitsPerComponent:8,bytesPerRow:W*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else{return[]}
        ctx.draw(cg,in:CGRect(x:0,y:0,width:W,height:H))
        var mask=[Bool](repeating:false,count:W*H);var bright=[Bool](repeating:false,count:W*H)
        for i in 0..<(W*H){
            let r=Double(px[i*4])/255,g=Double(px[i*4+1])/255,b=Double(px[i*4+2])/255
            // bright amber/yellow bulb
           if r>0.45 && g>0.22 && g<0.97 && b<0.60 && r>b+0.18 && g>b+0.05{mask[i]=true}
if r>0.90 && g>0.55 && g<0.92 && b<0.45 && r>b+0.45 && g>b+0.20{bright[i]=true}
        }
        var seen=[Bool](repeating:false,count:W*H)
        var out:[Blob]=[]
        for start in 0..<(W*H) where mask[start] && !seen[start]{
            var stack=[start];seen[start]=true
            var minX=W,maxX=0,minY=H,maxY=0,count=0,sumX=0,sumY=0
            while let cur=stack.popLast(){
                let x=cur%W,y=cur/W;count+=1;sumX+=x;sumY+=y
                minX=min(minX,x);maxX=max(maxX,x);minY=min(minY,y);maxY=max(maxY,y)
                for (dx,dy) in [(1,0),(-1,0),(0,1),(0,-1)]{
                    let nx=x+dx,ny=y+dy
                    if nx>=0 && nx<W && ny>=0 && ny<H{
                        let n=ny*W+nx
                        if mask[n] && !seen[n]{seen[n]=true;stack.append(n)}
                    }
                }
            }
            let bw=maxX-minX+1,bh=maxY-minY+1
           if count>=3 && bw>=2 && bh>=2 && bw<=36 && bh<=36 && abs(bw-bh)<=max(bw,bh)/2{
                out.append(Blob(x:Double(sumX/count)/Double(W),y:Double(sumY/count)/Double(H),w:Double(bw)/Double(W),h:Double(bh)/Double(H),area:count))
            }
        }
        if out.isEmpty{return[]}
        // group blobs into columns by x
        let sorted=out.sorted{$0.x<$1.x}
        var cols:[[Blob]]=[]
        for b in sorted{
            if var last=cols.last, abs(b.x-(last.map{$0.x}.reduce(0,+)/Double(last.count)))<0.035{last.append(b);cols[cols.count-1]=last}
            else{cols.append([b])}
        }
       var scored:[(col:[Blob],x:Double)]=[]
for col in cols where col.count>=3{
    let s=col.sorted{$0.y<$1.y}
    var best:[Blob]=[];var bs=1e9
    for i in 0..<s.count{for j in i+1..<s.count{for k in j+1..<s.count{
        let a=s[i],b=s[j],c=s[k]
        let d1=b.y-a.y,d2=c.y-b.y
        if d1<0.012||d2<0.012||abs(d1-d2)>max(d1,d2)*0.45{continue}
        let xs=[a.x,b.x,c.x]
        let score=(xs.max()!-xs.min()!)+abs(d1-d2)
        if score<bs{bs=score;best=[a,b,c]}
    }}}
    if !best.isEmpty{scored.append((col:best,x:best.map{$0.x}.reduce(0,+)/3))}
}
scored.sort{$0.x<$1.x}
let chosen:[Blob]
if scored.isEmpty{lockMiss+=1;if lockMiss>72{lockX=nil;lockBlipped=false};chosen=[]}
else{

    if let lx=lockX,let near=scored.min(by:{abs($0.x-lx)<abs($1.x-lx)}),abs(near.x-lx)<0.05{chosen=near.col;lockX=near.x}
   else if armed && lockX != nil{chosen=[]}else{let pick=scored.count>=2 ? (side==0 ? scored.first! : scored.last!) : scored.first!;lockX=pick.x;chosen=pick.col}
if chosen.isEmpty{lockMiss+=1;if lockMiss>72{lockX=nil;lockBlipped=false}}else{lockMiss=0}
}
let top=chosen.sorted{$0.y<$1.y}
stackFound = !top.isEmpty
guard let first=top.first else{return[]}
let cx=Int(first.x*Double(W)),cy=Int(first.y*Double(H))
var hits=0
for dy in -4...4{for dx in -4...4{
    let nx=cx+dx,ny=cy+dy
    if nx>=0 && nx<W && ny>=0 && ny<H && bright[ny*W+nx]{hits+=1}
}}
return hits>=3 ? [first] : []
    }
    func setupAudio(){
        try? AVAudioSession.sharedInstance().setCategory(.playback,options:[.mixWithOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        audio.attach(player);audio.connect(player,to:audio.mainMixerNode,format:nil);try? audio.start()
    }
    func beep(){
        let sr=44100.0,n=Int(sr*0.20)
        guard let buf=AVAudioPCMBuffer(pcmFormat:audio.mainMixerNode.outputFormat(forBus:0),frameCapacity:AVAudioFrameCount(n)) else{return}
        buf.frameLength=AVAudioFrameCount(n)
        for c in 0..<Int(buf.format.channelCount){ if let d=buf.floatChannelData?[c]{ for i in 0..<n{d[i]=Float(sin(2*Double.pi*1568*Double(i)/sr)*0.75)} } }
        if !audio.isRunning{try? audio.start()}
        player.scheduleBuffer(buf,at:nil,options:.interrupts);player.play()
    }
    func blip(){
    let sr=44100.0,n=Int(sr*0.07)
    guard let buf=AVAudioPCMBuffer(pcmFormat:audio.mainMixerNode.outputFormat(forBus:0),frameCapacity:AVAudioFrameCount(n)) else{return}
    buf.frameLength=AVAudioFrameCount(n)
    for c in 0..<Int(buf.format.channelCount){if let d=buf.floatChannelData?[c]{for i in 0..<n{d[i]=Float(sin(2*Double.pi*2200*Double(i)/sr))*0.5}}}
    if !audio.isRunning{try? audio.start()}
    player.scheduleBuffer(buf,at:nil,options:.interrupts);player.play()
}
}

struct ContentView:View{
    @StateObject var m=Model()
    var body:some View{
        VStack(spacing:10){
            Text("Drag Tree Beep").font(.title2.bold())
            Text(m.status).font(.footnote).multilineTextAlignment(.center)
            GeometryReader{geo in
                ZStack{
                    Color.black
                    if let f=m.frame{Image(uiImage:f).resizable().scaledToFit()}
                    ForEach(m.blobs){b in
                        Circle().stroke(Color.red,lineWidth:3)
                            .frame(width:max(24,b.w*geo.size.width),height:max(24,b.h*geo.size.height))
                            .position(x:b.x*geo.size.width,y:b.y*geo.size.height)
                    }
                }
            }.aspectRatio(9/16,contentMode:.fit)
            Text("Your yellows lit: \(m.litCount) / 3").font(.headline)
            HStack{
                Button("Register"){m.register()}
                Button("Start"){m.start()}
                Button("Stop"){m.stop()}
                Button("Beep"){m.beep()}
            }.buttonStyle(.bordered)
            Text("Tap your lane (as you look at the tree)").font(.footnote.bold())
            HStack(spacing:12){
                Button(m.side==0 ? "✓ LEFT LANE":"LEFT LANE"){m.side=0}
                    .font(.headline).frame(maxWidth:.infinity).padding(.vertical,10)
                    .background(m.side==0 ? Color.green : Color.gray.opacity(0.25))
                    .foregroundColor(m.side==0 ? .white : .primary).cornerRadius(10)
                Button(m.side==1 ? "✓ RIGHT LANE":"RIGHT LANE"){m.side=1}
                    .font(.headline).frame(maxWidth:.infinity).padding(.vertical,10)
                    .background(m.side==1 ? Color.green : Color.gray.opacity(0.25))
                    .foregroundColor(m.side==1 ? .white : .primary).cornerRadius(10)
            }
            HStack{Text("Interval");Slider(value:$m.intervalMs,in:300...700,step:10);Text("\(Int(m.intervalMs)) ms").frame(width:70)}
            HStack{Text("Offset");Slider(value:$m.offsetMs,in:-300...1000,step:10);Text("\(Int(m.offsetMs)) ms").frame(width:70)}
            HStack{
                Button("Offset -10"){m.offsetMs=max(-300,m.offsetMs-10)}
                Button("Offset +10"){m.offsetMs=min(1000,m.offsetMs+10)}
            }.buttonStyle(.bordered)
            if let e=m.lastErrorMs{Text("3rd yellow vs prediction: \(e) ms").font(.footnote)}
            Button(m.armed ? "DISARM":"AUTO ARM"){m.armed.toggle()}
                .font(.title3.bold()).buttonStyle(.borderedProminent)
                .tint(m.armed ? .red : .green)
        }.padding()
    }
}
