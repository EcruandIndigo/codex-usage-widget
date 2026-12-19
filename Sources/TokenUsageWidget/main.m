#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <sqlite3.h>
#import <fcntl.h>
#import <sys/stat.h>
#import <unistd.h>

static NSString *CurrentCodexBinary(void) {
    NSURL *app=[NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:@"com.openai.chat"];
    NSString *root=app.path?:@"/Applications/ChatGPT.app";
    for(NSString *relative in @[@"Contents/Resources/codex-cli/bin/codex",@"Contents/Resources/codex"]){
        NSString *candidate=[root stringByAppendingPathComponent:relative];
        if([NSFileManager.defaultManager isExecutableFileAtPath:candidate])return candidate;
    }
    return nil;
}
static NSString *LegacyTokenHistoryPath;
static NSString *TokenHistoryPath;
static NSString *const SelectedConsumptionWindowKey = @"CodexTokenUsageSelectedConsumptionWindow";
static const NSTimeInterval LiveUsageFallbackInterval = 15.0;
static const NSTimeInterval LocalTokenSampleInterval = 2.0;
static const NSTimeInterval ConsumptionWindows[] = {60.0, 3600.0, 86400.0};
static const NSInteger WeeklyWindowMinutes = 7 * 24 * 60;
static const CGFloat WidgetGridCell = 180.0;
static const CGFloat WidgetGridInset = 8.0;
static const NSSize WidgetWindowSize = {360.0, 180.0};
static const NSSize WidgetCardSize = {344.0, 164.0};

static NSColor *Color(CGFloat red, CGFloat green, CGFloat blue, CGFloat alpha) {
    return [NSColor colorWithSRGBRed:red green:green blue:blue alpha:alpha];
}

static NSColor *ReserveInk(void) { return Color(0.945, 0.953, 0.969, 1.0); }
static NSColor *ReserveMuted(void) { return Color(0.627, 0.667, 0.733, 1.0); }

typedef NS_ENUM(NSInteger, UsageBand) {
    UsageBandGreen,
    UsageBandYellow,
    UsageBandOrange,
    UsageBandRed,
};

static UsageBand UsageBandForRemaining(double remaining) {
    if (remaining >= 75.0) return UsageBandGreen;
    if (remaining >= 50.0) return UsageBandYellow;
    if (remaining >= 25.0) return UsageBandOrange;
    return UsageBandRed;
}

static NSColor *AccentForUsageBand(UsageBand band) {
    switch (band) {
        case UsageBandGreen: return Color(0.06, 1.0, 0.22, 1.0);
        case UsageBandYellow: return Color(1.0, 0.88, 0.08, 1.0);
        case UsageBandOrange: return Color(1.000, 0.608, 0.259, 1.0);
        case UsageBandRed: return Color(1.0, 0.12, 0.35, 1.0);
    }
}

static NSTextField *MakeLabel(NSString *text, NSRect frame, NSFont *font, NSColor *color, CGFloat kern) {
    NSTextField *label = [NSTextField labelWithString:text];
    label.frame = frame;
    label.font = font;
    label.textColor = color;
    label.backgroundColor = NSColor.clearColor;
    label.drawsBackground = NO;
    label.bordered = NO;
    label.editable = NO;
    label.selectable = NO;
    label.attributedStringValue = [[NSAttributedString alloc] initWithString:text attributes:@{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: color,
        NSKernAttributeName: @(kern),
    }];
    return label;
}

static void SetLifetimeLabel(NSTextField *label, NSString *value) {
    NSMutableParagraphStyle *paragraph = [[NSMutableParagraphStyle alloc] init];
    paragraph.alignment = NSTextAlignmentRight;
    NSMutableAttributedString *text = [[NSMutableAttributedString alloc] initWithString:@"LIFETIME: " attributes:@{
        NSFontAttributeName: [NSFont monospacedSystemFontOfSize:9 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName: ReserveMuted(),
        NSKernAttributeName: @(0.45),
    }];
    [text appendAttributedString:[[NSAttributedString alloc] initWithString:value attributes:@{
        NSFontAttributeName: [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName: ReserveInk(),
        NSKernAttributeName: @(-0.1),
    }]];
    [text addAttribute:NSParagraphStyleAttributeName value:paragraph range:NSMakeRange(0, text.length)];
    label.attributedStringValue = text;
    label.alignment = NSTextAlignmentRight;
}

static NSString *CompactTokenRate(double rate) {
    if (!isfinite(rate)) return @"—";
    if (rate >= 100000000.0) return [NSString stringWithFormat:@"%.0fM", rate / 1000000.0];
    if (rate >= 1000000.0) return [NSString stringWithFormat:@"%.1fM", floor(rate / 100000.0) / 10.0];
    if (rate >= 100000.0) return [NSString stringWithFormat:@"%.0fK", floor(rate / 1000.0)];
    if (rate >= 1000.0) return [NSString stringWithFormat:@"%.1fK", rate / 1000.0];
    return [NSString stringWithFormat:@"%.0f", rate];
}

static NSString *CompactLifetimeTokens(int64_t tokens) {
    if (tokens < 0) return @"—";
    double value = (double)tokens;
    if (value >= 1000000000000.0) return [NSString stringWithFormat:@"%.2fT", value / 1000000000000.0];
    if (value >= 100000000000.0) return [NSString stringWithFormat:@"%.0fB", value / 1000000000.0];
    if (value >= 10000000000.0) return [NSString stringWithFormat:@"%.1fB", value / 1000000000.0];
    if (value >= 1000000000.0) return [NSString stringWithFormat:@"%.2fB", value / 1000000000.0];
    if (value >= 100000000.0) return [NSString stringWithFormat:@"%.0fM", value / 1000000.0];
    if (value >= 1000000.0) return [NSString stringWithFormat:@"%.1fM", value / 1000000.0];
    if (value >= 1000.0) return [NSString stringWithFormat:@"%.1fK", value / 1000.0];
    return [NSString stringWithFormat:@"%lld", tokens];
}

static NSColor *NeonCyan(void) { return Color(0.58,0.83,0.87,1); }
static NSColor *NeonPink(void) { return Color(0.90,0.34,0.66,1); }
static NSColor *ActivityColor(double value, BOOL agents) {
    return AccentForUsageBand(value >= (agents?100:10000000) ? UsageBandRed :
                              value >= (agents?10:1000000) ? UsageBandYellow : UsageBandGreen);
}
static double GaugeFraction(double value, BOOL agents) {
    if(!isfinite(value)||value<=0)return 0;
    // log1p keeps zero representable; upper token decades have nearly equal angular spans.
    return MIN(1,agents?log1p(value)/log1p(1000):log1p(value/100000.0)/log1p(1000));
}
static double GaugeValueAtFraction(double fraction,BOOL agents) {
    return agents?expm1(fraction*log1p(1000)):100000*expm1(fraction*log1p(1000));
}
static NSFont *InstrumentFont(CGFloat size) {
    return [NSFont fontWithName:@"BankGothic-Medium" size:size]?:[NSFont monospacedSystemFontOfSize:size weight:NSFontWeightMedium];
}
static void DrawText(NSString *text,NSRect rect,NSFont *font,NSColor *color,NSTextAlignment alignment) {
    NSMutableParagraphStyle *p=[NSMutableParagraphStyle new];p.alignment=alignment;
    [text drawInRect:rect withAttributes:@{NSFontAttributeName:font,NSForegroundColorAttributeName:color,NSParagraphStyleAttributeName:p}];
}
static void StrokeLine(NSPoint a,NSPoint b,NSColor *color,CGFloat width) {
    [color setStroke];NSBezierPath *p=[NSBezierPath bezierPath];p.lineWidth=width;[p moveToPoint:a];[p lineToPoint:b];[p stroke];
}
static void NeonStroke(NSBezierPath *path,NSColor *color,CGFloat width,CGFloat blur) {
    [NSGraphicsContext saveGraphicsState];
    NSShadow *shadow=[NSShadow new];shadow.shadowColor=[color colorWithAlphaComponent:0.8];shadow.shadowOffset=NSZeroSize;shadow.shadowBlurRadius=blur;[shadow set];
    [color setStroke];path.lineWidth=width;[path stroke];
    [NSGraphicsContext restoreGraphicsState];
}
static NSBezierPath *ChamferedPath(NSRect r,CGFloat cut) {
    NSBezierPath *p=[NSBezierPath bezierPath];
    [p moveToPoint:NSMakePoint(NSMinX(r)+cut,NSMinY(r))];[p lineToPoint:NSMakePoint(NSMaxX(r)-cut,NSMinY(r))];
    [p lineToPoint:NSMakePoint(NSMaxX(r),NSMinY(r)+cut)];[p lineToPoint:NSMakePoint(NSMaxX(r),NSMaxY(r)-cut)];
    [p lineToPoint:NSMakePoint(NSMaxX(r)-cut,NSMaxY(r))];[p lineToPoint:NSMakePoint(NSMinX(r)+cut,NSMaxY(r))];
    [p lineToPoint:NSMakePoint(NSMinX(r),NSMaxY(r)-cut)];[p lineToPoint:NSMakePoint(NSMinX(r),NSMinY(r)+cut)];[p closePath];return p;
}
static void DigitalSegment(NSPoint a,NSPoint b,CGFloat thickness) {
    CGFloat dx=b.x-a.x,dy=b.y-a.y,len=hypot(dx,dy);if(len==0)return;
    CGFloat ux=dx/len,uy=dy/len,px=-uy*thickness/2,py=ux*thickness/2,tip=thickness*0.40;
    NSBezierPath *p=[NSBezierPath bezierPath];[p moveToPoint:a];
    [p lineToPoint:NSMakePoint(a.x+ux*tip+px,a.y+uy*tip+py)];
    [p lineToPoint:NSMakePoint(b.x-ux*tip+px,b.y-uy*tip+py)];[p lineToPoint:b];
    [p lineToPoint:NSMakePoint(b.x-ux*tip-px,b.y-uy*tip-py)];
    [p lineToPoint:NSMakePoint(a.x+ux*tip-px,a.y+uy*tip-py)];[p closePath];[p fill];
}
static void DrawDigital(NSString *text,NSRect rect,NSColor *color) {
    static const unsigned char masks[]={0x3f,0x06,0x5b,0x4f,0x66,0x6d,0x7d,0x07,0x7f,0x6f};
    CGFloat h=NSHeight(rect),units=0;
    for(NSUInteger i=0;i<text.length;i++)units += [text characterAtIndex:i]=='.'?0.22:([text characterAtIndex:i]=='%'?0.88:0.72);
    CGFloat scale=MIN(1,NSWidth(rect)/(units*h));h*=scale;
    CGFloat x=NSMidX(rect)-units*h/2,y=NSMidY(rect)-h/2,w=h*0.60,t=h*0.14;
    [NSGraphicsContext saveGraphicsState];NSShadow *glow=[NSShadow new];glow.shadowColor=[color colorWithAlphaComponent:0.18];glow.shadowOffset=NSZeroSize;glow.shadowBlurRadius=h*0.015;[glow set];
    for(NSUInteger i=0;i<text.length;i++){
        unichar ch=[text characterAtIndex:i];[color setFill];
        if(ch=='.'){[[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x,y+h-t,t,t)] fill];x+=h*.22;continue;}
        if(ch>='0'&&ch<='9'){
            NSPoint a=NSMakePoint(x+t*.50,y+t*.45),b=NSMakePoint(x+w-t*.50,y+t*.45),c=NSMakePoint(x+w-t*.30,y+h/2),d=NSMakePoint(x+w-t*.50,y+h-t*.45),e=NSMakePoint(x+t*.50,y+h-t*.45),f=NSMakePoint(x+t*.30,y+h/2);
            NSPoint starts[]={a,b,c,e,f,a,f},ends[]={b,c,d,d,e,f,c};
            for(int segment=0;segment<7;segment++)if(masks[ch-'0']&(1<<segment))DigitalSegment(starts[segment],ends[segment],t);
        }else if(ch=='K'){
            DigitalSegment(NSMakePoint(x+t/2,y),NSMakePoint(x+t/2,y+h),t);
            DigitalSegment(NSMakePoint(x+w,y),NSMakePoint(x+t,y+h/2),t);
            DigitalSegment(NSMakePoint(x+t,y+h/2),NSMakePoint(x+w,y+h),t);
        }else if(ch=='M'){
            DigitalSegment(NSMakePoint(x+t/2,y+h),NSMakePoint(x+t/2,y),t);
            DigitalSegment(NSMakePoint(x+t/2,y),NSMakePoint(x+w/2,y+h*.45),t);
            DigitalSegment(NSMakePoint(x+w/2,y+h*.45),NSMakePoint(x+w-t/2,y),t);
            DigitalSegment(NSMakePoint(x+w-t/2,y),NSMakePoint(x+w-t/2,y+h),t);
        }else if(ch=='%'){
            [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x,y+h*.06,h*.25,h*.25)] fill];
            [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x+h*.43,y+h*.69,h*.25,h*.25)] fill];
            DigitalSegment(NSMakePoint(x+h*.62,y),NSMakePoint(x+h*.05,y+h),t*.75);
        }else DigitalSegment(NSMakePoint(x,y+h/2),NSMakePoint(x+w,y+h/2),t);
        x+=h*(ch=='%'?.88:.72);
    }
    [NSGraphicsContext restoreGraphicsState];
}

@interface OutrunButton : NSButton
@property(nonatomic) BOOL circular;
@end
@implementation OutrunButton
- (BOOL)isFlipped { return YES; }
- (void)drawRect:(NSRect)dirtyRect {
    BOOL selected=self.state==NSControlStateValueOn,pressed=self.cell.highlighted;
    NSColor *accent=self.circular?NeonPink():(selected?NeonPink():Color(.32,.38,.49,1));
    NSRect rect=NSInsetRect(self.bounds,1.5,self.circular?1.5:3);
    NSBezierPath *shape=self.circular?[NSBezierPath bezierPathWithOvalInRect:rect]:ChamferedPath(rect,3.0);
    [(pressed?Color(.16,.12,.23,1):(selected?Color(.13,.08,.19,.95):Color(.035,.025,.075,.88))) setFill];[shape fill];
    NeonStroke(shape,accent,.65,0);
    if(self.circular){
        [self.image drawInRect:NSInsetRect(self.bounds,5,5) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
    }else{
        DrawText(self.title,NSMakeRect(0,NSMidY(self.bounds)-5,NSWidth(self.bounds),12),InstrumentFont(8),selected?NSColor.whiteColor:NeonCyan(),NSTextAlignmentCenter);
    }
    if(self.window.isKeyWindow && self.window.firstResponder==self)NeonStroke(shape,NSColor.whiteColor,1,0);
}
@end

@interface UsageCardView : NSView
@property(nonatomic) BOOL hasUsage;
@property(nonatomic) double remainingPercent;
@property(nonatomic) double currentTokensPerMinute;
@property(nonatomic) NSTimeInterval nextResetAt;
@property(nonatomic) NSTimeInterval lastUsageAt;
@property(nonatomic) NSInteger bankedResets;
@property(nonatomic) NSInteger activeAgents;
@property(nonatomic) NSInteger lifetimeAgents;
@property(nonatomic) int64_t lifetimeTokens;
@property(nonatomic) BOOL agentsMode;
@property(nonatomic,copy) NSString *loadError;
@property(nonatomic,strong) NSImage *backgroundArt;
@property(nonatomic,strong) NSTextField *lifetimeLabel;
@property(nonatomic,strong) OutrunButton *modeButton;
@property(nonatomic,strong) NSArray<OutrunButton *> *rangeButtons;
@property(nonatomic) NSInteger selectedRangeIndex;
@property(nonatomic) NSPoint dragStartMouse;
@property(nonatomic) NSPoint dragStartWindowOrigin;
@property(nonatomic) BOOL didDrag;
@property(nonatomic,copy) void (^dragEndedHandler)(void);
@property(nonatomic,copy) void (^rangeChangedHandler)(NSInteger rangeIndex);
- (void)updateWithRemainingPercent:(double)remaining nextResetAt:(NSTimeInterval)nextReset;
- (void)updateConsumptionRate:(double)tokensPerMinute;
- (void)updateLifetimeTokens:(int64_t)lifetimeTokens;
- (void)updateBankedResets:(NSInteger)count;
- (void)updateActiveAgents:(NSInteger)active lifetime:(NSInteger)lifetime;
- (void)selectRangeIndex:(NSInteger)index animated:(BOOL)animated notify:(BOOL)notify;
- (void)showLoadError:(NSString *)error;
@end

@implementation UsageCardView
- (BOOL)isFlipped { return YES; }
- (instancetype)initWithFrame:(NSRect)frame {
    if(!(self=[super initWithFrame:frame]))return nil;
    self.currentTokensPerMinute=NAN;self.lifetimeTokens=-1;self.bankedResets=-1;self.activeAgents=-1;self.lifetimeAgents=-1;
    self.wantsLayer=YES;self.layer.cornerRadius=9;self.layer.masksToBounds=YES;
    NSString *(^assetPath)(NSString *,NSString *)=^NSString *(NSString *name,NSString *ext){
        NSString *path=[NSBundle.mainBundle pathForResource:name ofType:ext];
        if(!path)path=[NSProcessInfo.processInfo.environment[@"OUTRUN_ASSETS"] stringByAppendingPathComponent:[name stringByAppendingPathExtension:ext]];
        return path;
    };
    self.backgroundArt=[[NSImage alloc] initWithContentsOfFile:assetPath(@"outrun-background",@"png")];
    self.lifetimeLabel=MakeLabel(@"",NSMakeRect(190,137,132,20),[NSFont monospacedSystemFontOfSize:9 weight:NSFontWeightSemibold],ReserveMuted(),.45);
    self.lifetimeLabel.accessibilityElement=YES;[self addSubview:self.lifetimeLabel];
    self.modeButton=[OutrunButton buttonWithTitle:@"" target:self action:@selector(toggleMode:)];
    self.modeButton.circular=YES;self.modeButton.frame=NSMakeRect(84,106,26,26);self.modeButton.bordered=NO;
    self.modeButton.image=[[NSImage alloc] initWithContentsOfFile:assetPath(@"openai",@"svg")];
    self.modeButton.image.template=NO;self.modeButton.toolTip=@"Switch between token usage and local agent activity";
    self.modeButton.accessibilityLabel=@"Show agents";[self addSubview:self.modeButton];
    NSMutableArray *buttons=[NSMutableArray array];NSArray *titles=@[@"1 min",@"60 min",@"24 hour"];
    for(NSInteger i=0;i<3;i++){
        OutrunButton *b=[OutrunButton buttonWithTitle:titles[i] target:self action:@selector(rangeClicked:)];
        b.frame=NSMakeRect(196+47*i,110,44,24);b.tag=i;b.bordered=NO;
        b.toolTip=[NSString stringWithFormat:@"Tokens per minute averaged over %@",titles[i]];b.accessibilityLabel=b.toolTip;
        [buttons addObject:b];[self addSubview:b];
    }
    self.rangeButtons=buttons;[self selectRangeIndex:0 animated:NO notify:NO];[self updateLifetimeTokens:-1];
    self.accessibilityElement=YES;self.accessibilityRole=NSAccessibilityGroupRole;self.accessibilityLabel=@"Codex Outrun usage dashboard";
    return self;
}
- (void)drawRect:(NSRect)dirtyRect {
    [Color(.02,.02,.08,1) setFill];NSRectFill(self.bounds);
    [self.backgroundArt drawInRect:self.bounds fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:@{NSImageHintInterpolation:@(NSImageInterpolationHigh)}];
    [NSGraphicsContext saveGraphicsState];
    NSAffineTransform *transform=[NSAffineTransform transform];[transform scaleXBy:NSWidth(self.bounds)/1774 yBy:NSHeight(self.bounds)/887];[transform concat];
    double value=self.agentsMode?(self.activeAgents>=0?self.activeAgents:NAN):self.currentTokensPerMinute;
    double fraction=GaugeFraction(value,self.agentsMode);
    const CGFloat cx=1345,cy=475,radius=323;
    double zoneEdges[]={0,GaugeFraction(self.agentsMode?10:1000000,self.agentsMode),
        GaugeFraction(self.agentsMode?100:10000000,self.agentsMode),1};
    for(int zone=0;zone<3;zone++)for(int active=0;active<2;active++){
        double from=zoneEdges[zone],to=active?MIN(zoneEdges[zone+1],fraction):zoneEdges[zone+1];
        if(to<=from||(active&&!isfinite(value)))continue;
        NSBezierPath *arc=[NSBezierPath bezierPath];arc.lineWidth=27;arc.lineCapStyle=NSLineCapStyleButt;
        for(int i=0;i<=96;i++){
            double a=M_PI+M_PI*(from+(to-from)*i/96.0);
            NSPoint p=NSMakePoint(cx+cos(a)*radius,cy+sin(a)*radius);
            if(!i)[arc moveToPoint:p];else[arc lineToPoint:p];
        }
        NSColor *color=ActivityColor(GaugeValueAtFraction((zoneEdges[zone]+zoneEdges[zone+1])/2,self.agentsMode),self.agentsMode);
        [[color colorWithAlphaComponent:active?.82:.20] setStroke];[arc stroke];
    }
    NSString *digits=self.agentsMode?(self.activeAgents>=0?[NSString stringWithFormat:@"%02ld",(long)self.activeAgents]:@"—"):CompactTokenRate(value);
    DrawDigital(digits,NSMakeRect(1140,295,410,133),isfinite(value)?NeonCyan():ReserveMuted());
    DrawText(self.agentsMode?@"ACTIVE AGENTS":@"TOKENS / MIN",NSMakeRect(1110,438,470,43),InstrumentFont(39),NeonCyan(),NSTextAlignmentCenter);
    NSArray *labels=self.agentsMode?@[@"0",@"10",@"100",@"1K"]:@[@"0",@"1M",@"10M",@"100M"];
    double tickValues[]={0,self.agentsMode?10:1000000,self.agentsMode?100:10000000,self.agentsMode?1000:100000000};
    for(int i=0;i<4;i++){
        double f=GaugeFraction(tickValues[i],self.agentsMode);CGFloat x=1010+670*f;
        StrokeLine(NSMakePoint(x,505),NSMakePoint(x,516),[NeonCyan() colorWithAlphaComponent:.45],1.5);
        DrawText(labels[i],NSMakeRect(x-62,526,124,43),InstrumentFont(36),ReserveMuted(),NSTextAlignmentCenter);
    }
    DrawDigital(self.hasUsage?[NSString stringWithFormat:@"%.0f%%",self.remainingPercent]:@"—",NSMakeRect(112,563,290,105),self.hasUsage?NeonCyan():ReserveMuted());
    DrawText(self.hasUsage?@"REMAINING":@"OFFLINE",NSMakeRect(110,678,297,42),InstrumentFont(36),self.hasUsage?NeonCyan():ReserveMuted(),NSTextAlignmentCenter);
    if(self.agentsMode)DrawText(@"0–9 LOW  10–99 MID  100+ HIGH",NSMakeRect(1000,618,695,64),InstrumentFont(35),ReserveMuted(),NSTextAlignmentCenter);
    [NSGraphicsContext restoreGraphicsState];
    NSBezierPath *border=[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds,.5,.5) xRadius:9 yRadius:9];
    [Color(.33,.29,.40,.8) setStroke];border.lineWidth=.6;[border stroke];
    // Footer values retain their native placement and readable size over the empty artwork rail.
    [Color(.015,.02,.075,.35) setFill];[[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(7,139,330,21) xRadius:5 yRadius:5] fill];
    NSBezierPath *pole=[NSBezierPath bezierPath];[pole moveToPoint:NSMakePoint(15,143)];[pole lineToPoint:NSMakePoint(13,156)];NeonStroke(pole,NeonCyan(),.75,1);
    for(int y=0;y<3;y++)for(int x=0;x<4;x++){[((x+y)%2==0?NeonCyan():Color(.02,.04,.10,1)) setFill];NSRectFill(NSMakeRect(16+x*2.3,143+y*2.3,2.3,2.3));}
    NSString *reset=@"—";if(self.hasUsage){NSDateFormatter *fmt=[NSDateFormatter new];fmt.locale=[NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];fmt.timeZone=NSTimeZone.localTimeZone;fmt.dateFormat=@"MM/dd h:mma";reset=[fmt stringFromDate:[NSDate dateWithTimeIntervalSince1970:self.nextResetAt]];}
    DrawText(reset,NSMakeRect(34,145,110,14),InstrumentFont(8.5),NeonCyan(),NSTextAlignmentLeft);
    NSBezierPath *roof=[NSBezierPath bezierPath];[roof moveToPoint:NSMakePoint(158,146)];[roof lineToPoint:NSMakePoint(164,142)];[roof lineToPoint:NSMakePoint(170,146)];[roof closePath];NeonStroke(roof,NeonPink(),.65,1);
    for(int i=0;i<3;i++)StrokeLine(NSMakePoint(160+i*4,148),NSMakePoint(160+i*4,154),NeonPink(),.65);
    StrokeLine(NSMakePoint(158,156),NSMakePoint(170,156),NeonPink(),.65);
    DrawText(self.hasUsage&&self.bankedResets>=0?[NSString stringWithFormat:@"%ld",(long)self.bankedResets]:@"—",NSMakeRect(176,144,20,14),InstrumentFont(10),NeonCyan(),NSTextAlignmentLeft);
}
- (void)rangeClicked:(NSButton *)sender {[self selectRangeIndex:sender.tag animated:YES notify:YES];}
- (void)selectRangeIndex:(NSInteger)index animated:(BOOL)animated notify:(BOOL)notify {
    self.selectedRangeIndex=MAX(0,MIN(2,index));
    for(OutrunButton *b in self.rangeButtons){b.state=b.tag==self.selectedRangeIndex?NSControlStateValueOn:NSControlStateValueOff;b.needsDisplay=YES;}
    if(notify&&self.rangeChangedHandler)self.rangeChangedHandler(self.selectedRangeIndex);self.needsDisplay=YES;
}
- (void)toggleMode:(id)sender {
    self.agentsMode=!self.agentsMode;for(NSButton *b in self.rangeButtons)b.hidden=self.agentsMode;
    self.modeButton.accessibilityLabel=self.agentsMode?@"Show token usage":@"Show agents";self.modeButton.state=self.agentsMode?NSControlStateValueOn:NSControlStateValueOff;
    self.modeButton.needsDisplay=YES;[self updateLifetimeTokens:self.lifetimeTokens];[self updateConsumptionRate:self.currentTokensPerMinute];self.needsDisplay=YES;
}
- (NSView *)hitTest:(NSPoint)point {NSView *hit=[super hitTest:point];return [hit isKindOfClass:NSButton.class]?hit:(hit?self:nil);}
- (void)mouseDown:(NSEvent *)event {self.dragStartMouse=NSEvent.mouseLocation;self.dragStartWindowOrigin=self.window.frame.origin;self.didDrag=NO;}
- (void)mouseDragged:(NSEvent *)event {NSPoint p=NSEvent.mouseLocation;CGFloat dx=p.x-self.dragStartMouse.x,dy=p.y-self.dragStartMouse.y;if(hypot(dx,dy)>=2)self.didDrag=YES;[self.window setFrameOrigin:NSMakePoint(self.dragStartWindowOrigin.x+dx,self.dragStartWindowOrigin.y+dy)];}
- (void)mouseUp:(NSEvent *)event {if(self.didDrag&&self.dragEndedHandler)self.dragEndedHandler();}
- (void)updateWithRemainingPercent:(double)remaining nextResetAt:(NSTimeInterval)nextReset {self.hasUsage=YES;self.remainingPercent=remaining;self.nextResetAt=nextReset;self.lastUsageAt=NSDate.date.timeIntervalSince1970;self.loadError=nil;self.needsDisplay=YES;}
- (void)updateBankedResets:(NSInteger)count {self.bankedResets=count;self.needsDisplay=YES;}
- (void)updateConsumptionRate:(double)rate {
    self.currentTokensPerMinute=rate;self.needsDisplay=YES;
    if(!self.agentsMode&&!isfinite(rate)){self.toolTip=@"Token rate unavailable";return;}
    self.toolTip=self.agentsMode?@"Working local Codex chats and their spawned agents. Idle chats and internal system agents are excluded. Activity bands: green 0–9, yellow 10–99, red 100 or more. The logarithmic gauge caps at 1,000; the number shows the full count. These are activity levels, not account concurrency limits.":[NSString stringWithFormat:@"%.0f tokens/min over %@. Green below 1M; yellow 1M to below 10M; red 10M–100M. Gauge uses a logarithmic scale with a zero origin; values above 100M saturate the arc. These are chosen activity bands, not OpenAI limits.",rate,@[@"1 minute",@"60 minutes",@"24 hours"][self.selectedRangeIndex]];
}
- (void)updateLifetimeTokens:(int64_t)tokens {
    self.lifetimeTokens=tokens;SetLifetimeLabel(self.lifetimeLabel,self.agentsMode?(self.lifetimeAgents>=0?[NSString stringWithFormat:@"%ld",(long)self.lifetimeAgents]:@"—"):CompactLifetimeTokens(tokens));
    self.lifetimeLabel.accessibilityLabel=self.agentsMode?@"Lifetime locally spawned agents":@"Lifetime locally metered tokens";self.lifetimeLabel.accessibilityValue=self.lifetimeLabel.stringValue;
    self.lifetimeLabel.toolTip=self.agentsMode?@"Locally recorded spawned agents across sessions, including archived agents. Primary chats and internal guardians are excluded.":@"Locally metered tokens. Includes the prior total when available. Missing history may leave gaps. Each new response counts once.";
}
- (NSString *)accessibilityValue {
    NSString *metric=self.agentsMode?(self.activeAgents>=0?[NSString stringWithFormat:@"%ld active local agents. Activity: green 0 through 9, yellow 10 through 99, red 100 or more.",(long)self.activeAgents]:@"Active agent count unavailable"):(isfinite(self.currentTokensPerMinute)?[NSString stringWithFormat:@"%.0f tokens per minute averaged over %@",self.currentTokensPerMinute,@[@"one minute",@"60 minutes",@"24 hours"][self.selectedRangeIndex]]:@"Token rate unavailable");
    NSString *bank=self.bankedResets>=0?[NSString stringWithFormat:@"%ld banked resets",(long)self.bankedResets]:@"Banked reset count unavailable";
    NSString *account=self.hasUsage?[NSString stringWithFormat:@"%.0f percent remaining. Next reset %@. %@.",self.remainingPercent,[NSDate dateWithTimeIntervalSince1970:self.nextResetAt],bank]:@"Account usage unavailable";
    return [account stringByAppendingFormat:@" %@",metric];
}
- (NSArray *)accessibilityChildren {NSMutableArray *children=[NSMutableArray arrayWithObjects:self.modeButton,self.lifetimeLabel,nil];if(!self.agentsMode)[children addObjectsFromArray:self.rangeButtons];return children;}
- (void)updateActiveAgents:(NSInteger)active lifetime:(NSInteger)lifetime {self.activeAgents=active;self.lifetimeAgents=lifetime;if(self.agentsMode)[self updateLifetimeTokens:self.lifetimeTokens];self.needsDisplay=YES;}
- (void)showLoadError:(NSString *)error {self.hasUsage=NO;self.loadError=error;self.bankedResets=-1;self.needsDisplay=YES;}
@end

static BOOL FiniteNumber(id value) {
    return [value isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)value)!=CFBooleanGetTypeID()
        && isfinite([value doubleValue]);
}
static BOOL ValidCount(NSNumber *value) {
    return FiniteNumber(value) && value.doubleValue>=0 && value.doubleValue<(double)INT64_MAX
        && trunc(value.doubleValue)==value.doubleValue;
}

static NSDictionary *WeeklyAccountSnapshot(NSDictionary *result, NSTimeInterval now) {
    if(![result isKindOfClass:NSDictionary.class])return nil;
    NSDictionary *by=result[@"rateLimitsByLimitId"];
    NSDictionary *limit=[by isKindOfClass:NSDictionary.class]?by[@"codex"]:nil;
    if(![limit isKindOfClass:NSDictionary.class])limit=result[@"rateLimits"];
    if(![limit isKindOfClass:NSDictionary.class])return nil;
    for(NSString *key in @[@"primary",@"secondary"]){
        NSDictionary *window=limit[key];
        if(![window isKindOfClass:NSDictionary.class])continue;
        NSNumber *duration=window[@"windowDurationMins"],*used=window[@"usedPercent"],*reset=window[@"resetsAt"];
        if(!FiniteNumber(duration) || duration.doubleValue!=WeeklyWindowMinutes)continue;
        if(!FiniteNumber(used) || used.doubleValue<0 || used.doubleValue>100 ||
           !FiniteNumber(reset) || reset.doubleValue<=now)return nil;
        NSDictionary *credits=result[@"rateLimitResetCredits"];
        NSNumber *bank=[credits isKindOfClass:NSDictionary.class]?credits[@"availableCount"]:nil;
        NSInteger count=ValidCount(bank)?bank.integerValue:-1;
        return @{@"remaining":@(100-used.doubleValue),@"reset":reset,@"bank":@(count)};
    }
    return nil;
}
static NSString *NewestCodexStateDatabasePath(void) {
    NSString *home=[NSHomeDirectory() stringByAppendingPathComponent:@".codex"];
    NSInteger version=-1; NSString *path=nil;
    NSRegularExpression *re=[NSRegularExpression regularExpressionWithPattern:@"^state_([0-9]+)\\.sqlite$" options:0 error:nil];
    for(NSString *entry in [NSFileManager.defaultManager contentsOfDirectoryAtPath:home error:nil]) {
        NSTextCheckingResult *m=[re firstMatchInString:entry options:0 range:NSMakeRange(0,entry.length)];
        if(m) { NSInteger v=[[entry substringWithRange:[m rangeAtIndex:1]] integerValue];if(v>version){version=v;path=[home stringByAppendingPathComponent:entry];} }
    }
    return path;
}
static int64_t ReadLegacyTotal(void) {
    sqlite3 *db=NULL;sqlite3_stmt *q=NULL;int64_t total=-1;
    if(sqlite3_open_v2(LegacyTokenHistoryPath.fileSystemRepresentation,&db,SQLITE_OPEN_READONLY,NULL)==SQLITE_OK &&
       sqlite3_prepare_v2(db,"SELECT total_tokens FROM meter_state WHERE singleton=1",-1,&q,NULL)==SQLITE_OK && sqlite3_step(q)==SQLITE_ROW &&
       sqlite3_column_type(q,0)==SQLITE_INTEGER && sqlite3_column_int64(q,0)>=0)total=sqlite3_column_int64(q,0);
    sqlite3_finalize(q);if(db)sqlite3_close(db);return total;
}
static NSDictionary *ParseUsageRecord(NSData *line, NSString *owner) {
    NSDictionary *event=[NSJSONSerialization JSONObjectWithData:line options:0 error:nil];
    if(![event isKindOfClass:NSDictionary.class] || ![event[@"type"] isEqual:@"token_usage_record"])return nil;
    NSDictionary *p=event[@"payload"];
    if(![p isKindOfClass:NSDictionary.class] || ![p[@"thread_id"] isEqual:owner])return nil;
    NSString *rid=p[@"response_id"];
    NSDictionary *usage=p[@"usage"];
    NSNumber *total=[usage isKindOfClass:NSDictionary.class]?usage[@"total_tokens"]:nil;
    if(![rid isKindOfClass:NSString.class] || !rid.length || !ValidCount(total))return nil;
    NSString *stamp=event[@"timestamp"];
    if(![stamp isKindOfClass:NSString.class])return nil;
    static NSISO8601DateFormatter *fmt;static dispatch_once_t once;
    dispatch_once(&once,^{fmt=[NSISO8601DateFormatter new];fmt.formatOptions=NSISO8601DateFormatWithInternetDateTime|NSISO8601DateFormatWithFractionalSeconds;});
    NSDate *date=[fmt dateFromString:stamp];
    if(!date) { NSISO8601DateFormatter *plain=[NSISO8601DateFormatter new];date=[plain dateFromString:stamp]; }
    if(!date)return nil;
    return @{@"id":rid,@"tokens":@(total.longLongValue),@"at":@(date.timeIntervalSince1970)};
}
static BOOL ShouldCountActiveThread(NSString *source,BOOL spawned) {
    if(!source.length)return spawned;
    id metadata=[NSJSONSerialization JSONObjectWithData:[source dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    id subagent=[metadata isKindOfClass:NSDictionary.class]?metadata[@"subagent"]:nil;
    if([subagent isKindOfClass:NSDictionary.class]&&[subagent[@"other"] isEqual:@"guardian"])return NO;
    return subagent?spawned:YES;
}
static NSInteger WriterLockState(NSString *threadID,NSString *directory) {
    NSString *path=[directory stringByAppendingPathComponent:[threadID stringByAppendingString:@".lock"]];
    int fd=open(path.fileSystemRepresentation,O_RDONLY);
    if(fd<0)return errno==ENOENT?0:-1;
    struct flock lock={0};lock.l_type=F_WRLCK;lock.l_whence=SEEK_SET;
    int result=fcntl(fd,F_GETLK,&lock);close(fd);
    return result<0?-1:(lock.l_type!=F_UNLCK?1:0);
}
static int64_t FileTimeNS(struct timespec time) {
    return (int64_t)time.tv_sec * 1000000000LL + time.tv_nsec;
}

@interface TokenHistoryStore : NSObject {
    sqlite3_stmt *_cursorLookup;
}
@property(nonatomic) sqlite3 *database;
@property(nonatomic) BOOL sampleComplete;
@property(nonatomic) sqlite3 *codexStateDatabase;
@property(nonatomic) sqlite3 *historyDatabase;
@property(nonatomic,copy) NSString *writerLockDirectory;
@property(nonatomic) NSInteger activeAgents;
@property(nonatomic) NSInteger lifetimeAgents;
- (int64_t)currentMeteredTokenTotal;
- (double)averageTokensPerMinuteOver:(NSTimeInterval)window lifetimeTokens:(int64_t)total now:(NSTimeInterval)now;
- (BOOL)ingestRollout:(NSString *)path owner:(NSString *)owner;
- (void)refreshAgents;
@end
@implementation TokenHistoryStore
- (instancetype)init {
    if(!(self=[super init]))return nil;
    self.activeAgents=-1;self.lifetimeAgents=-1;
    self.writerLockDirectory=[NSHomeDirectory() stringByAppendingPathComponent:@".codex/thread-writer-locks"];
    if(!TokenHistoryPath)TokenHistoryPath=[NSHomeDirectory() stringByAppendingPathComponent:
        @"Library/Application Support/HCOS/Codex Usage/token-history-responses-v4.sqlite3"];
    if(!LegacyTokenHistoryPath)LegacyTokenHistoryPath=[TokenHistoryPath.stringByDeletingLastPathComponent
        stringByAppendingPathComponent:@"token-history-local-v3.sqlite3"];
    [NSFileManager.defaultManager createDirectoryAtPath:TokenHistoryPath.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    if(sqlite3_open_v2(TokenHistoryPath.fileSystemRepresentation,&_database,SQLITE_OPEN_READWRITE|SQLITE_OPEN_CREATE|SQLITE_OPEN_FULLMUTEX,NULL)!=SQLITE_OK)return self;
    sqlite3_busy_timeout(self.database,1000);
    sqlite3_exec(self.database,"PRAGMA journal_mode=WAL; CREATE TABLE IF NOT EXISTS response_usage(response_id TEXT PRIMARY KEY,thread_id TEXT NOT NULL,at REAL NOT NULL,tokens INTEGER NOT NULL CHECK(tokens>=0)); CREATE INDEX IF NOT EXISTS response_time ON response_usage(at); CREATE TABLE IF NOT EXISTS meter_state(singleton INTEGER PRIMARY KEY CHECK(singleton=1),baseline INTEGER NOT NULL,cutover REAL NOT NULL);",NULL,NULL,NULL);
    // Old cursors lack file times. Reindex once with response deduplication, leaving the old table usable by a rollback.
    const char *schema="CREATE TABLE IF NOT EXISTS rollout_cursors_v2("
        "thread_id TEXT PRIMARY KEY,path TEXT NOT NULL,inode INTEGER NOT NULL,offset INTEGER NOT NULL,"
        "size INTEGER NOT NULL,mtime_ns INTEGER NOT NULL,ctime_ns INTEGER NOT NULL)";
    if(sqlite3_exec(self.database,schema,NULL,NULL,NULL)!=SQLITE_OK)return self;
    const char *lookup="SELECT path,inode,offset,size,mtime_ns,ctime_ns FROM rollout_cursors_v2 WHERE thread_id=?";
    if(sqlite3_prepare_v2(self.database,lookup,-1,&_cursorLookup,NULL)!=SQLITE_OK)return self;
    sqlite3_stmt *q=NULL;
    if(sqlite3_prepare_v2(self.database,"INSERT OR IGNORE INTO meter_state VALUES(1,-1,?)",-1,&q,NULL)==SQLITE_OK){
        sqlite3_bind_double(q,1,NSDate.date.timeIntervalSince1970);sqlite3_step(q);
    }
    sqlite3_finalize(q);
    q=NULL;
    BOOL unknown=sqlite3_prepare_v2(self.database,"SELECT 1 FROM meter_state WHERE singleton=1 AND baseline<0",-1,&q,NULL)==SQLITE_OK && sqlite3_step(q)==SQLITE_ROW;
    sqlite3_finalize(q);
    if(unknown)[self recoverBaseline];
    NSString *state=NewestCodexStateDatabasePath();
    if(state)sqlite3_open_v2(state.fileSystemRepresentation,&_codexStateDatabase,SQLITE_OPEN_READONLY|SQLITE_OPEN_FULLMUTEX,NULL);
    NSString *history=[NSHomeDirectory() stringByAppendingPathComponent:@".codex/thread_history_1.sqlite"];
    sqlite3_open_v2(history.fileSystemRepresentation,&_historyDatabase,SQLITE_OPEN_READONLY|SQLITE_OPEN_FULLMUTEX,NULL);
    return self;
}
- (void)dealloc { sqlite3_finalize(_cursorLookup);if(self.database)sqlite3_close(self.database);if(self.codexStateDatabase)sqlite3_close(self.codexStateDatabase);if(self.historyDatabase)sqlite3_close(self.historyDatabase); }
- (BOOL)ingestRollout:(NSString *)path owner:(NSString *)owner {
    struct stat st;
    if(stat(path.fileSystemRepresentation,&st)!=0)return errno==ENOENT;
    if(!S_ISREG(st.st_mode)||!_cursorLookup)return NO;
    sqlite3_stmt *q=_cursorLookup;
    if(sqlite3_bind_text(q,1,owner.UTF8String,-1,SQLITE_TRANSIENT)!=SQLITE_OK)return NO;
    int result=sqlite3_step(q);
    int64_t offset=0;
    BOOL unchanged=NO;
    if(result==SQLITE_ROW) {
        NSString *old=[NSString stringWithUTF8String:(const char *)sqlite3_column_text(q,0)];
        int64_t inode=sqlite3_column_int64(q,1),position=sqlite3_column_int64(q,2),size=sqlite3_column_int64(q,3);
        if([old isEqual:path] && inode==(int64_t)st.st_ino && position>=0 && position<=size) {
            // Track the observed length separately from the last complete line.
            unchanged=size==st.st_size && sqlite3_column_int64(q,4)==FileTimeNS(st.st_mtimespec)
                && sqlite3_column_int64(q,5)==FileTimeNS(st.st_ctimespec);
            // Only growth can resume at the last complete line. Replay rewrites from zero.
            if(st.st_size>size)offset=position;
        }
    }
    sqlite3_reset(q);
    if(result!=SQLITE_ROW && result!=SQLITE_DONE)return NO;
    if(unchanged)return YES;

    FILE *file=fopen(path.fileSystemRepresentation,"rb");
    if(!file)return errno==ENOENT;
    struct stat opened;
    if(fstat(fileno(file),&opened)!=0 || !S_ISREG(opened.st_mode)){fclose(file);return NO;}
    if(opened.st_ino!=st.st_ino || opened.st_size!=st.st_size ||
       FileTimeNS(opened.st_ctimespec)!=FileTimeNS(st.st_ctimespec))offset=0;
    st=opened;
    q=NULL;
    if(fseeko(file,offset,SEEK_SET)!=0){fclose(file);return NO;}
    if(sqlite3_exec(self.database,"BEGIN IMMEDIATE",NULL,NULL,NULL)!=SQLITE_OK){fclose(file);return NO;}
    BOOL ok=sqlite3_prepare_v2(self.database,"INSERT OR IGNORE INTO response_usage VALUES(?,?,?,?)",-1,&q,NULL)==SQLITE_OK;
    char *bytes=NULL;size_t capacity=0;ssize_t len;
    while(ok && (len=getline(&bytes,&capacity,file))>=0) {
        if(len==0 || bytes[len-1]!='\n')break; // Re-read an incomplete final line on the next poll.
        offset=ftello(file);
        if(!strstr(bytes,"\"token_usage_record\""))continue;
        @autoreleasepool {
            NSDictionary *r=ParseUsageRecord([NSData dataWithBytes:bytes length:(NSUInteger)len],owner);
            if(!r)continue;
            sqlite3_bind_text(q,1,[r[@"id"] UTF8String],-1,SQLITE_TRANSIENT);
            sqlite3_bind_text(q,2,owner.UTF8String,-1,SQLITE_TRANSIENT);
            sqlite3_bind_double(q,3,[r[@"at"] doubleValue]);sqlite3_bind_int64(q,4,[r[@"tokens"] longLongValue]);
            if(sqlite3_step(q)!=SQLITE_DONE)ok=NO;
            sqlite3_reset(q);sqlite3_clear_bindings(q);
        }
    }
    if(ferror(file))ok=NO;free(bytes);fclose(file);sqlite3_finalize(q);q=NULL;
    const char *save="INSERT OR REPLACE INTO rollout_cursors_v2(thread_id,path,inode,offset,size,mtime_ns,ctime_ns)"
                     " VALUES(?,?,?,?,?,?,?)";
    if(ok && sqlite3_prepare_v2(self.database,save,-1,&q,NULL)==SQLITE_OK){
        sqlite3_bind_text(q,1,owner.UTF8String,-1,SQLITE_TRANSIENT);sqlite3_bind_text(q,2,path.UTF8String,-1,SQLITE_TRANSIENT);
        sqlite3_bind_int64(q,3,st.st_ino);sqlite3_bind_int64(q,4,offset);
        sqlite3_bind_int64(q,5,st.st_size);
        sqlite3_bind_int64(q,6,FileTimeNS(st.st_mtimespec));
        sqlite3_bind_int64(q,7,FileTimeNS(st.st_ctimespec));
        ok=sqlite3_step(q)==SQLITE_DONE;
    }else ok=NO;
    sqlite3_finalize(q);
    if(ok)ok=sqlite3_exec(self.database,"COMMIT",NULL,NULL,NULL)==SQLITE_OK;
    if(!ok)sqlite3_exec(self.database,"ROLLBACK",NULL,NULL,NULL);
    return ok;
}
- (void)recoverBaseline {
    struct stat st;
    BOOL absent=lstat(LegacyTokenHistoryPath.fileSystemRepresentation,&st)<0 && errno==ENOENT;
    int64_t legacy=absent?0:ReadLegacyTotal();
    if(legacy<0)return; // Retry an unreadable legacy store on the next successful poll.
    sqlite3_stmt *q=NULL;
    const char *sql="UPDATE meter_state SET baseline=?,cutover=CASE WHEN ? THEN 0 ELSE cutover END WHERE singleton=1 AND baseline<0";
    if(sqlite3_prepare_v2(self.database,sql,-1,&q,NULL)==SQLITE_OK){
        sqlite3_bind_int64(q,1,legacy);sqlite3_bind_int(q,2,absent);sqlite3_step(q);
    }
    sqlite3_finalize(q);
}
- (int64_t)currentMeteredTokenTotal {
    self.sampleComplete=NO;
    if(!self.database||!self.codexStateDatabase)return -1;
    sqlite3_stmt *q=NULL;BOOL ok=YES;int result;
    if(sqlite3_prepare_v2(self.codexStateDatabase,"SELECT id,rollout_path FROM threads",-1,&q,NULL)!=SQLITE_OK)return -1;
    while((result=sqlite3_step(q))==SQLITE_ROW) {
        NSString *owner=[NSString stringWithUTF8String:(const char *)sqlite3_column_text(q,0)];
        NSString *path=[NSString stringWithUTF8String:(const char *)sqlite3_column_text(q,1)];
        if(![self ingestRollout:path owner:owner])ok=NO;
    }sqlite3_finalize(q);if(result!=SQLITE_DONE||!ok)return -1;
    int64_t total=-1;
    self.sampleComplete=YES;
    const char *sql="SELECT CASE WHEN baseline<0 THEN -1 ELSE baseline+COALESCE((SELECT SUM(tokens) FROM response_usage WHERE at>=cutover),0) END FROM meter_state WHERE singleton=1";
    if(sqlite3_prepare_v2(self.database,sql,-1,&q,NULL)==SQLITE_OK && sqlite3_step(q)==SQLITE_ROW){
        total=sqlite3_column_int64(q,0);
        if(total<0){
            sqlite3_reset(q);
            [self recoverBaseline];
            if(sqlite3_step(q)==SQLITE_ROW)total=sqlite3_column_int64(q,0);
        }
    }
    sqlite3_finalize(q);return total;
}
- (double)averageTokensPerMinuteOver:(NSTimeInterval)window lifetimeTokens:(int64_t)total now:(NSTimeInterval)now {
    if(!self.database||window<=0)return NAN;
    sqlite3_stmt *q=NULL;double rate=NAN;
    if(sqlite3_prepare_v2(self.database,"SELECT COALESCE(SUM(tokens),0) FROM response_usage WHERE at>? AND at<=?",-1,&q,NULL)==SQLITE_OK){
        sqlite3_bind_double(q,1,now-window);sqlite3_bind_double(q,2,now);
        if(sqlite3_step(q)==SQLITE_ROW)rate=sqlite3_column_double(q,0)/(window/60.0);
    }sqlite3_finalize(q);return rate;
}
- (void)refreshAgents {
    self.activeAgents=-1;self.lifetimeAgents=-1;
    if(!self.codexStateDatabase)return;
    sqlite3_stmt *q=NULL;
    if(sqlite3_prepare_v2(self.codexStateDatabase,"SELECT DISTINCT child_thread_id FROM thread_spawn_edges",-1,&q,NULL)!=SQLITE_OK)return;
    NSMutableSet *children=[NSMutableSet set];int result;
    while((result=sqlite3_step(q))==SQLITE_ROW)[children addObject:[NSString stringWithUTF8String:(const char *)sqlite3_column_text(q,0)]];
    sqlite3_finalize(q);if(result!=SQLITE_DONE)return;
    if(sqlite3_prepare_v2(self.codexStateDatabase,"SELECT id,source FROM threads",-1,&q,NULL)!=SQLITE_OK)return;
    NSMutableSet *eligible=[NSMutableSet set];
    while((result=sqlite3_step(q))==SQLITE_ROW){
        NSString *tid=[NSString stringWithUTF8String:(const char *)sqlite3_column_text(q,0)];
        NSString *source=[NSString stringWithUTF8String:(const char *)sqlite3_column_text(q,1)];
        if(ShouldCountActiveThread(source,[children containsObject:tid]))[eligible addObject:tid];
        else [children removeObject:tid]; // Exclude known guardians, retaining archived children without a thread row.
    }sqlite3_finalize(q);if(result!=SQLITE_DONE)return;
    self.lifetimeAgents=children.count;
    if(!self.historyDatabase)return;
    const char *sql="WITH latest AS (SELECT thread_id,status,ROW_NUMBER() OVER(PARTITION BY thread_id ORDER BY rollout_ordinal DESC) n FROM thread_turns) SELECT thread_id FROM latest WHERE n=1 AND status='inProgress'";
    if(sqlite3_prepare_v2(self.historyDatabase,sql,-1,&q,NULL)!=SQLITE_OK)return;
    NSInteger active=0;BOOL unknown=NO;
    while((result=sqlite3_step(q))==SQLITE_ROW){
        NSString *tid=[NSString stringWithUTF8String:(const char *)sqlite3_column_text(q,0)];
        if(![eligible containsObject:tid])continue;
        NSInteger state=WriterLockState(tid,self.writerLockDirectory);if(state<0)unknown=YES;else active+=state;
    }sqlite3_finalize(q);if(result==SQLITE_DONE&&!unknown)self.activeAgents=active;
}
@end

@interface LiveUsageClient : NSObject
@property(nonatomic, strong) NSTask *task;
@property(nonatomic, strong) NSPipe *inputPipe;
@property(nonatomic, strong) NSPipe *outputPipe;
@property(nonatomic, strong) NSMutableData *outputBuffer;
@property(nonatomic, strong) NSMutableSet<NSNumber *> *rateLimitRequestIDs;
@property(nonatomic) NSInteger nextRequestID;
@property(nonatomic) BOOL initialized;
@property(nonatomic) BOOL stopping;
@property(nonatomic) NSTimeInterval lastRequestAt;
@property(nonatomic) NSTimeInterval startedAt;
@property(nonatomic, copy) void (^usageHandler)(double remainingPercent, NSTimeInterval nextResetAt, NSInteger bankedResets);
@property(nonatomic, copy) void (^errorHandler)(NSString *message);
- (void)start;
- (void)requestUsage;
- (void)stop;
@end

@implementation LiveUsageClient

- (void)retireConnection {
    self.outputPipe.fileHandleForReading.readabilityHandler=nil;
    self.outputPipe=nil;
    [self.rateLimitRequestIDs removeAllObjects];
    self.initialized=NO;
}

- (void)deliverData:(NSData *)data fromHandle:(NSFileHandle *)handle {
    if(!self.stopping && self.task.running && self.outputPipe.fileHandleForReading==handle)
        [self consumeOutputData:data];
}

- (void)start {
    if (self.task.running || self.stopping) return;

    [self retireConnection];
    self.nextRequestID = 6;
    self.outputBuffer = [NSMutableData data];
    self.rateLimitRequestIDs = [NSMutableSet set];
    self.inputPipe = [NSPipe pipe];
    self.outputPipe = [NSPipe pipe];

    NSTask *task = [[NSTask alloc] init];
    NSString *binary=CurrentCodexBinary();
    if(!binary){if(self.errorHandler)self.errorHandler(@"Codex executable unavailable");return;}
    task.executableURL = [NSURL fileURLWithPath:binary];
    task.arguments = @[@"app-server", @"--listen", @"stdio://"];
    self.startedAt=NSDate.date.timeIntervalSince1970;
    task.standardInput = self.inputPipe;
    task.standardOutput = self.outputPipe;
    task.standardError = NSFileHandle.fileHandleWithStandardError;
    self.task = task;

    __weak typeof(self) weakSelf = self;
    self.outputPipe.fileHandleForReading.readabilityHandler = ^(NSFileHandle *handle) {
        NSData *data = handle.availableData;
        if (data.length == 0) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf deliverData:data fromHandle:handle];
        });
    };
    task.terminationHandler = ^(NSTask *finishedTask) {
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) self = weakSelf;
            if (!self || self.task != finishedTask) return;
            [self retireConnection];
            if (!self.stopping) {
                if (self.errorHandler) self.errorHandler(@"Live usage connection interrupted; reconnecting");
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{ [weakSelf start]; });
            }
        });
    };

    NSError *launchError = nil;
    if (![task launchAndReturnError:&launchError]) {
        if (self.errorHandler) self.errorHandler(launchError.localizedDescription ?: @"Unable to start live usage service");
        return;
    }

    [self sendMessage:@{
        @"method": @"initialize",
        @"id": @0,
        @"params": @{
            @"clientInfo": @{
                @"name": @"hcos_codex_usage_widget",
                @"title": @"HCOS Codex Usage Widget",
                @"version": @"2.0.0",
            },
        },
    }];
}

- (void)sendMessage:(NSDictionary *)message {
    if (!self.task.running) return;
    NSError *serializationError = nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:message options:0 error:&serializationError];
    if (!json) {
        if (self.errorHandler) self.errorHandler(serializationError.localizedDescription);
        return;
    }
    NSMutableData *line = [json mutableCopy];
    [line appendBytes:"\n" length:1];
    @try {
        [self.inputPipe.fileHandleForWriting writeData:line];
    } @catch (NSException *exception) {
        if (self.errorHandler) self.errorHandler(exception.reason ?: @"Unable to query live usage");
    }
}

- (void)requestUsage {
    NSTimeInterval now=NSDate.date.timeIntervalSince1970;
    if(!self.task.running){[self start];return;}
    if(!self.initialized){
        if(now-self.startedAt>20){[self retireConnection];[self.task terminate];if(self.errorHandler)self.errorHandler(@"Codex connection timed out");}
        return;
    }
    if(self.rateLimitRequestIDs.count && now-self.lastRequestAt>20){
        [self retireConnection];
        [self.task terminate];
        if(self.errorHandler)self.errorHandler(@"Usage request timed out");
        return;
    }
    if(self.rateLimitRequestIDs.count)return;
    NSNumber *requestID=@(self.nextRequestID++);[self.rateLimitRequestIDs addObject:requestID];self.lastRequestAt=now;
    [self sendMessage:@{@"method":@"account/rateLimits/read",@"id":requestID}];
}

- (void)consumeOutputData:(NSData *)data {
    [self.outputBuffer appendData:data];
    const uint8_t *bytes = self.outputBuffer.bytes;
    NSUInteger start = 0;
    for (NSUInteger index = 0; index < self.outputBuffer.length; index++) {
        if (bytes[index] != '\n') continue;
        NSData *lineData = [self.outputBuffer subdataWithRange:NSMakeRange(start, index - start)];
        start = index + 1;
        if (lineData.length == 0) continue;
        NSDictionary *message = [NSJSONSerialization JSONObjectWithData:lineData options:0 error:nil];
        if ([message isKindOfClass:NSDictionary.class]) [self consumeMessage:message];
    }
    if (start > 0) {
        [self.outputBuffer replaceBytesInRange:NSMakeRange(0, start) withBytes:NULL length:0];
    }
}

- (void)consumeMessage:(NSDictionary *)message {
    NSNumber *messageID = message[@"id"];
    if(messageID && !ValidCount(messageID))return;
    id error=message[@"error"];
    id detail=[error isKindOfClass:NSDictionary.class]?error[@"message"]:nil;
    NSString *reason=[detail isKindOfClass:NSString.class] && [detail length]?detail:nil;
    if ([messageID isEqual:@0]) {
        if(self.initialized)return;
        if (error || ![message[@"result"] isKindOfClass:NSDictionary.class]) {
            if (self.errorHandler) self.errorHandler(reason ?: @"Live usage initialization failed");
            return;
        }
        self.initialized = YES;
        [self sendMessage:@{ @"method": @"initialized", @"params": @{} }];
        [self requestUsage];
        return;
    }

    if ([message[@"method"] isEqual:@"account/rateLimits/updated"]) {
        // Rolling notifications can be sparse, so immediately fetch a complete snapshot.
        [self requestUsage];
        return;
    }

    if(!messageID || ![self.rateLimitRequestIDs containsObject:messageID])return;
    [self.rateLimitRequestIDs removeObject:messageID];
    if(error){
        if(self.errorHandler)self.errorHandler(reason?:@"Live usage request failed");return;
    }
    NSDictionary *snapshot=WeeklyAccountSnapshot(message[@"result"],NSDate.date.timeIntervalSince1970);
    if(!snapshot){if(self.errorHandler)self.errorHandler(@"Current weekly usage unavailable");return;}
    if(self.usageHandler)self.usageHandler([snapshot[@"remaining"] doubleValue],[snapshot[@"reset"] doubleValue],[snapshot[@"bank"] integerValue]);
}

- (void)stop {
    self.stopping = YES;
    [self retireConnection];
    if (self.task.running) [self.task terminate];
}

@end

static NSArray<NSValue *> *NativeWidgetFramesOnScreen(NSScreen *screen) {
    CGDirectDisplayID displayID = [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
    CGRect displayBounds = CGDisplayBounds(displayID);
    NSArray *windowInfo = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly,
                                                                       kCGNullWindowID));
    NSMutableArray<NSValue *> *frames = [NSMutableArray array];
    for (NSDictionary *window in windowInfo) {
        if (![window[(id)kCGWindowOwnerName] isEqual:@"Notification Center"]) continue;
        if ([window[(id)kCGWindowLayer] integerValue] >= 0) continue;

        CGRect cgFrame = CGRectZero;
        NSDictionary *bounds = window[(id)kCGWindowBounds];
        if (![bounds isKindOfClass:NSDictionary.class]
            || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bounds, &cgFrame)) continue;
        if (!CGRectIntersectsRect(displayBounds, cgFrame)) continue;

        NSRect frame = NSMakeRect(NSMinX(screen.frame) + (CGRectGetMinX(cgFrame) - CGRectGetMinX(displayBounds)),
                                  NSMinY(screen.frame) + (CGRectGetMaxY(displayBounds) - CGRectGetMaxY(cgFrame)),
                                  CGRectGetWidth(cgFrame), CGRectGetHeight(cgFrame));
        [frames addObject:[NSValue valueWithRect:frame]];
    }
    return frames;
}

static NSPoint NearestGridOrigin(NSRect currentFrame, NSRect visible, NSArray<NSValue *> *occupiedFrames) {
    NSPoint nearestAny = NSMakePoint(NSMinX(visible) + WidgetGridInset,
                                     NSMaxY(visible) - WidgetGridInset - WidgetWindowSize.height);
    NSPoint nearestAvailable = nearestAny;
    CGFloat nearestAnyDistance = CGFLOAT_MAX;
    CGFloat nearestAvailableDistance = CGFLOAT_MAX;

    for (CGFloat x = NSMinX(visible) + WidgetGridInset;
         x + WidgetWindowSize.width <= NSMaxX(visible) + WidgetGridInset + 0.5;
         x += WidgetGridCell) {
        for (CGFloat y = NSMaxY(visible) - WidgetGridInset - WidgetWindowSize.height;
             y >= NSMinY(visible) - WidgetGridInset - 0.5;
             y -= WidgetGridCell) {
            NSRect candidate = NSMakeRect(round(x), round(y), WidgetWindowSize.width, WidgetWindowSize.height);
            CGFloat distance = hypot(currentFrame.origin.x - candidate.origin.x,
                                     currentFrame.origin.y - candidate.origin.y);
            if (distance < nearestAnyDistance) {
                nearestAnyDistance = distance;
                nearestAny = candidate.origin;
            }

            BOOL occupied = NO;
            for (NSValue *value in occupiedFrames) {
                if (NSIntersectsRect(candidate, value.rectValue)) {
                    occupied = YES;
                    break;
                }
            }
            if (!occupied && distance < nearestAvailableDistance) {
                nearestAvailableDistance = distance;
                nearestAvailable = candidate.origin;
            }
        }
    }
    return nearestAvailableDistance < CGFLOAT_MAX ? nearestAvailable : nearestAny;
}

@interface WidgetWindow : NSWindow
@end

@implementation WidgetWindow
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

@interface AppDelegate : NSObject <NSApplicationDelegate>
@property(nonatomic, strong) WidgetWindow *window;
@property(nonatomic, strong) UsageCardView *card;
@property(nonatomic, strong) NSTimer *refreshTimer;
@property(nonatomic, strong) NSTimer *tokenSampleTimer;
@property(nonatomic, strong) LiveUsageClient *liveUsageClient;
@property(nonatomic, strong) TokenHistoryStore *tokenHistoryStore;
@property(nonatomic) int64_t latestLifetimeTokens;
@property(nonatomic) NSTimeInterval latestTokenSampleAt;
@property(nonatomic) BOOL samplingTokens;
@property(nonatomic, strong) NSArray<NSNumber *> *consumptionRates;
@property(nonatomic) NSInteger selectedConsumptionWindowIndex;
@end

@implementation AppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    self.tokenHistoryStore = [[TokenHistoryStore alloc] init];
    self.selectedConsumptionWindowIndex = [NSUserDefaults.standardUserDefaults integerForKey:SelectedConsumptionWindowKey];
    if (self.selectedConsumptionWindowIndex < 0 || self.selectedConsumptionWindowIndex > 2) {
        self.selectedConsumptionWindowIndex = 0;
    }
    [self createWindow];
    [self installContextMenu];
    [self sampleLocalTokenUsage];
    [self startLiveUsage];
    self.refreshTimer = [NSTimer scheduledTimerWithTimeInterval:LiveUsageFallbackInterval
                                                        target:self
                                                      selector:@selector(refreshUsage)
                                                      userInfo:nil
                                                       repeats:YES];
    self.tokenSampleTimer = [NSTimer scheduledTimerWithTimeInterval:LocalTokenSampleInterval
                                                             target:self
                                                           selector:@selector(sampleLocalTokenUsage)
                                                           userInfo:nil
                                                            repeats:YES];
}

- (void)createWindow {
    self.window = [[WidgetWindow alloc] initWithContentRect:NSMakeRect(0, 0, WidgetWindowSize.width, WidgetWindowSize.height)
                                                 styleMask:NSWindowStyleMaskBorderless
                                                   backing:NSBackingStoreBuffered
                                                     defer:NO];
    self.window.backgroundColor = NSColor.clearColor;
    self.window.opaque = NO;
    self.window.hasShadow = YES;
    self.window.acceptsMouseMovedEvents = YES;
    self.window.movableByWindowBackground = NO;
    self.window.hidesOnDeactivate = NO;
    self.window.level = kCGDesktopIconWindowLevel + 1;
    fprintf(stdout, "widget_level=%ld normal_window_level=%ld\n",
            (long)self.window.level, (long)NSNormalWindowLevel);
    fflush(stdout);
    self.window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                     NSWindowCollectionBehaviorStationary |
                                     NSWindowCollectionBehaviorIgnoresCycle;

    NSView *container = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, WidgetWindowSize.width, WidgetWindowSize.height)];
    self.card = [[UsageCardView alloc] initWithFrame:NSMakeRect(WidgetGridInset, WidgetGridInset,
                                                               WidgetCardSize.width, WidgetCardSize.height)];
    __weak typeof(self) weakSelf = self;
    self.card.dragEndedHandler = ^{
        [weakSelf snapToNearestGridPositionAnimated:YES];
    };
    self.card.rangeChangedHandler = ^(NSInteger rangeIndex) {
        typeof(self) self = weakSelf;
        if (!self) return;
        self.selectedConsumptionWindowIndex = rangeIndex;
        [NSUserDefaults.standardUserDefaults setInteger:rangeIndex forKey:SelectedConsumptionWindowKey];
        [self updateDisplayedConsumptionRate];
    };
    [self.card selectRangeIndex:self.selectedConsumptionWindowIndex animated:NO notify:NO];
    [container addSubview:self.card];
    self.window.contentView = container;

    BOOL restored = [self.window setFrameUsingName:@"CodexTokenUsageWidgetFrame"];
    if (restored) {
        NSRect restoredFrame = self.window.frame;
        restoredFrame.size = WidgetWindowSize;
        [self.window setFrame:restoredFrame display:NO];
    }
    if (!restored && NSScreen.mainScreen) {
        NSRect visible = NSScreen.mainScreen.visibleFrame;
        [self.window setFrameOrigin:NSMakePoint(NSMaxX(visible) - WidgetWindowSize.width - WidgetGridInset,
                                                NSMaxY(visible) - WidgetWindowSize.height - WidgetGridInset)];
    }
    [self.window setFrameAutosaveName:@"CodexTokenUsageWidgetFrame"];
    [self.window orderFront:nil];
    [self snapToNearestGridPositionAnimated:NO];
}

- (void)snapToNearestGridPositionAnimated:(BOOL)animated {
    NSRect currentFrame = self.window.frame;
    NSPoint center = NSMakePoint(NSMidX(currentFrame), NSMidY(currentFrame));
    NSScreen *targetScreen = NSScreen.mainScreen;
    for (NSScreen *screen in NSScreen.screens) {
        if (NSPointInRect(center, screen.frame)) {
            targetScreen = screen;
            break;
        }
    }
    if (!targetScreen) return;

    NSRect visible = targetScreen.visibleFrame;
    NSPoint nearest = NearestGridOrigin(currentFrame, visible, NativeWidgetFramesOnScreen(targetScreen));

    void (^saveFrame)(void) = ^{
        [self.window saveFrameUsingName:@"CodexTokenUsageWidgetFrame"];
    };
    if (!animated || NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion) {
        [self.window setFrameOrigin:nearest];
        saveFrame();
        return;
    }

    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = 0.22;
        context.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.2 :0.0 :0.0 :1.0];
        [[self.window animator] setFrameOrigin:nearest];
    } completionHandler:saveFrame];
}

- (void)installContextMenu {
    NSMenu *menu = [[NSMenu alloc] init];
    NSMenuItem *refresh = [[NSMenuItem alloc] initWithTitle:@"Refresh"
                                                    action:@selector(refreshUsage)
                                             keyEquivalent:@"r"];
    refresh.target = self;
    [menu addItem:refresh];
    [menu addItem:NSMenuItem.separatorItem];
    NSMenuItem *quit = [[NSMenuItem alloc] initWithTitle:@"Quit Widget"
                                                 action:@selector(quitWidget)
                                          keyEquivalent:@"q"];
    quit.target = self;
    [menu addItem:quit];
    self.card.menu = menu;
}

- (void)refreshUsage {
    [self.liveUsageClient requestUsage];
    [self sampleLocalTokenUsage];
}

- (void)startLiveUsage {
    self.liveUsageClient = [[LiveUsageClient alloc] init];
    __weak typeof(self) weakSelf = self;
    self.liveUsageClient.usageHandler = ^(double remainingPercent, NSTimeInterval nextResetAt, NSInteger bankedResets) {
        typeof(self) self = weakSelf;
        if (!self) return;
        [self.card updateWithRemainingPercent:remainingPercent nextResetAt:nextResetAt];
        [self.card updateBankedResets:bankedResets];
        fprintf(stdout, "live_usage remaining=%.0f next_reset=%.0f bank=%ld\n", remainingPercent, nextResetAt, (long)bankedResets);
        fflush(stdout);
    };
    self.liveUsageClient.errorHandler = ^(NSString *message) {
        typeof(self) self = weakSelf;
        fprintf(stderr, "live_usage_error=%s\n", message.UTF8String);
        fflush(stderr);
        if (!self) return;
        [self.card showLoadError:message];
    };
    [self.liveUsageClient start];
}

- (void)sampleLocalTokenUsage {
    if(self.card.hasUsage && (NSDate.date.timeIntervalSince1970-self.card.lastUsageAt>45 || self.card.nextResetAt<=NSDate.date.timeIntervalSince1970))
        [self.card showLoadError:@"Usage data expired; reconnecting"];
    if(self.samplingTokens)return;
    self.samplingTokens=YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{
        int64_t total=[self.tokenHistoryStore currentMeteredTokenTotal];
        NSTimeInterval now=NSDate.date.timeIntervalSince1970;
        NSMutableArray *rates=[NSMutableArray array];
        for(int i=0;i<3;i++)[rates addObject:@(self.tokenHistoryStore.sampleComplete?[self.tokenHistoryStore averageTokensPerMinuteOver:ConsumptionWindows[i] lifetimeTokens:total now:now]:NAN)];
        [self.tokenHistoryStore refreshAgents];
        NSInteger active=self.tokenHistoryStore.activeAgents,lifetime=self.tokenHistoryStore.lifetimeAgents;
        dispatch_async(dispatch_get_main_queue(),^{
            self.samplingTokens=NO;self.latestLifetimeTokens=total;self.latestTokenSampleAt=now;self.consumptionRates=rates;
            [self.card updateLifetimeTokens:total];[self.card updateActiveAgents:active lifetime:lifetime];[self updateDisplayedConsumptionRate];
        });
    });
}
- (void)updateDisplayedConsumptionRate {
    NSInteger index=self.selectedConsumptionWindowIndex;
    double rate=self.consumptionRates.count==3?self.consumptionRates[index].doubleValue:NAN;
    [self.card updateConsumptionRate:rate];
    fprintf(stdout,"token_rate source=deduplicated_responses window=%.0f rate=%.2f total=%lld active_agents=%ld lifetime_agents=%ld\n",ConsumptionWindows[index],rate,self.latestLifetimeTokens,(long)self.card.activeAgents,(long)self.card.lifetimeAgents);fflush(stdout);
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    [self.refreshTimer invalidate];
    [self.tokenSampleTimer invalidate];
    [self.liveUsageClient stop];
}

- (void)quitWidget {
    [NSApp terminate:nil];
}

@end

static int RenderPreview(NSString *outputPath, NSDictionary *fixture) {
    (void)NSApplication.sharedApplication;
    NSView *container = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, WidgetWindowSize.width, WidgetWindowSize.height)];
    UsageCardView *card = [[UsageCardView alloc] initWithFrame:NSMakeRect(WidgetGridInset, WidgetGridInset,
                                                                         WidgetCardSize.width, WidgetCardSize.height)];
    [container addSubview:card];
    NSError *stateError = nil;
    NSDictionary *account=WeeklyAccountSnapshot(fixture[@"account"],NSDate.date.timeIntervalSince1970);
    if(account){[card updateWithRemainingPercent:[account[@"remaining"] doubleValue] nextResetAt:[account[@"reset"] doubleValue]];[card updateBankedResets:[account[@"bank"] integerValue]];}
    else [card showLoadError:@"Usage data unavailable"];
    [card updateLifetimeTokens:ValidCount(fixture[@"lifetimeTokens"])?[fixture[@"lifetimeTokens"] longLongValue]:-1];
    NSNumber *rate=fixture[@"rate"];
    [card updateConsumptionRate:FiniteNumber(rate)&&rate.doubleValue>=0?rate.doubleValue:NAN];
    [card updateActiveAgents:ValidCount(fixture[@"activeAgents"])?[fixture[@"activeAgents"] integerValue]:-1
                    lifetime:ValidCount(fixture[@"lifetimeAgents"])?[fixture[@"lifetimeAgents"] integerValue]:-1];
    if([fixture[@"agentsMode"] isEqual:@YES])[card toggleMode:nil];

    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, WidgetWindowSize.width, WidgetWindowSize.height)
                                                   styleMask:NSWindowStyleMaskBorderless
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
    window.backgroundColor = NSColor.clearColor;
    window.opaque = NO;
    window.contentView = container;
    [card layoutSubtreeIfNeeded];
    [card displayIfNeeded];

    NSBitmapImageRep *bitmap = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
        pixelsWide:(NSInteger)(WidgetWindowSize.width*2) pixelsHigh:(NSInteger)(WidgetWindowSize.height*2)
        bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSCalibratedRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    bitmap.size=WidgetWindowSize;
    [container cacheDisplayInRect:container.bounds toBitmapImageRep:bitmap];
    NSData *png = [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    if (![png writeToFile:outputPath options:NSDataWritingAtomic error:&stateError]) {
        fprintf(stderr, "Unable to write preview: %s\n", stateError.localizedDescription.UTF8String);
        return 1;
    }
    printf("%s\n", outputPath.UTF8String);
    return 0;
}

static int RunSelfTest(void) {
    NSRect visible = NSMakeRect(0, 0, 1440, 900);
    NSPoint lowerLeft = NearestGridOrigin(NSMakeRect(38, 31, WidgetWindowSize.width, WidgetWindowSize.height),
                                          visible, @[]);
    NSPoint upperRight = NearestGridOrigin(NSMakeRect(1090, 690, WidgetWindowSize.width, WidgetWindowSize.height),
                                           visible, @[]);
    NSArray<NSValue *> *occupied = @[
        [NSValue valueWithRect:NSMakeRect(8, 712, 180, 180)],
        [NSValue valueWithRect:NSMakeRect(188, 712, 180, 180)],
    ];
    NSPoint avoidsNativeWidgets = NearestGridOrigin(NSMakeRect(10, 710,
                                                                WidgetWindowSize.width,
                                                                WidgetWindowSize.height),
                                                     visible, occupied);
    CGWindowLevel widgetLevel = kCGDesktopIconWindowLevel + 1;

    BOOL sizeValid = NSEqualSizes(WidgetWindowSize, NSMakeSize(360, 180))
                     && NSEqualSizes(WidgetCardSize, NSMakeSize(344, 164));
    BOOL gridValid = NSEqualPoints(lowerLeft, NSMakePoint(8, -8))
                     && NSEqualPoints(upperRight, NSMakePoint(1088, 712))
                     && NSEqualPoints(avoidsNativeWidgets, NSMakePoint(8, 532));
    BOOL levelValid = widgetLevel > kCGDesktopIconWindowLevel && widgetLevel < NSNormalWindowLevel;
    BOOL consumptionValid = [CompactTokenRate(0) isEqual:@"0"]
                            && [CompactTokenRate(12500) isEqual:@"12.5K"]
                            && [CompactTokenRate(1250000) isEqual:@"1.2M"]
                            && ConsumptionWindows[0] == 60.0
                            && ConsumptionWindows[1] == 3600.0
                            && ConsumptionWindows[2] == 86400.0;
    BOOL lifetimeFormattingValid = [CompactLifetimeTokens(0) isEqual:@"0"]
                                   && [CompactLifetimeTokens(1355096565) isEqual:@"1.36B"]
                                   && [CompactLifetimeTokens(10682913692) isEqual:@"10.7B"]
                                   && [CompactLifetimeTokens(125000000000) isEqual:@"125B"];
    BOOL meteringValid = GaugeFraction(0,NO)==0 && GaugeFraction(100000000,NO)==1
                         && fabs((GaugeFraction(100000000,NO)-GaugeFraction(10000000,NO))-(GaugeFraction(10000000,NO)-GaugeFraction(1000000,NO)))<0.02;
    BOOL bandsValid = UsageBandForRemaining(100.0) == UsageBandGreen
                      && UsageBandForRemaining(75.0) == UsageBandGreen
                      && UsageBandForRemaining(74.9) == UsageBandYellow
                      && UsageBandForRemaining(50.0) == UsageBandYellow
                      && UsageBandForRemaining(49.9) == UsageBandOrange
                      && UsageBandForRemaining(25.0) == UsageBandOrange
                      && UsageBandForRemaining(24.9) == UsageBandRed
                      && UsageBandForRemaining(0.0) == UsageBandRed;
    if (!sizeValid || !gridValid || !levelValid || !bandsValid || !consumptionValid
        || !lifetimeFormattingValid || !meteringValid) {
        fprintf(stderr, "self_test_failed size=%d grid=%d level=%d bands=%d consumption=%d lifetime=%d metering=%d lower_left=(%.0f,%.0f) upper_right=(%.0f,%.0f) avoids_native=(%.0f,%.0f) level_value=%d\n",
                sizeValid, gridValid, levelValid, bandsValid, consumptionValid, lifetimeFormattingValid,
                meteringValid, lowerLeft.x, lowerLeft.y,
                upperRight.x, upperRight.y, avoidsNativeWidgets.x, avoidsNativeWidgets.y, widgetLevel);
        return 1;
    }

    printf("self_test_passed window=360x180 card=344x164 grid_cell=180 avoids_native=(8,532) consumption_windows=1m_60m_24h lifetime=compact_billions metering=deduplicated_responses bands=green75_yellow50_orange25_red0 widget_level=%d normal_level=%ld\n",
           widgetLevel, (long)NSNormalWindowLevel);
    return 0;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc == 2 && strcmp(argv[1], "--self-test") == 0) {
            return RunSelfTest();
        }
        if ((argc == 3 || argc == 4) && strcmp(argv[1], "--render-preview") == 0) {
            NSDictionary *fixture=@{};
            if(argc==4){
                NSData *data=[NSData dataWithContentsOfFile:[NSString stringWithUTF8String:argv[3]]];
                fixture=data?[NSJSONSerialization JSONObjectWithData:data options:0 error:nil]:nil;
                if(![fixture isKindOfClass:NSDictionary.class]){
                    fprintf(stderr,"Expected a readable JSON object for the preview fixture.\n");
                    return 1;
                }
            }
            return RenderPreview([NSString stringWithUTF8String:argv[2]],fixture);
        }
        NSApplication *application = NSApplication.sharedApplication;
        AppDelegate *delegate = [[AppDelegate alloc] init];
        application.delegate = delegate;
        [application run];
    }
    return 0;
}
