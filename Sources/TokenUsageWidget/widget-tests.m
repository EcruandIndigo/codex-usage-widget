#define main WidgetMain
#include "main.m"
#undef main
#include <sys/wait.h>

static void Check(BOOL valid,const char *name) { if(!valid){fprintf(stderr,"FAIL: %s\n",name);exit(1);} }
static NSData *Event(NSString *owner,NSString *rid,int tokens,NSString *stamp) {
    return [NSJSONSerialization dataWithJSONObject:@{@"type":@"token_usage_record",@"timestamp":stamp,@"payload":@{@"thread_id":owner,@"response_id":rid,@"usage":@{@"total_tokens":@(tokens),@"cached_input_tokens":@999,@"reasoning_output_tokens":@888}}} options:0 error:nil];
}
static void CheckAgentActivity(TokenHistoryStore *store,NSString *dir) {
    sqlite3_close(store.codexStateDatabase);sqlite3_close(store.historyDatabase);
    sqlite3 *state=NULL,*history=NULL;sqlite3_open(":memory:",&state);sqlite3_open(":memory:",&history);
    store.codexStateDatabase=state;store.historyDatabase=history;store.writerLockDirectory=dir;
    Check(sqlite3_exec(state,"CREATE TABLE threads(id TEXT PRIMARY KEY,source TEXT); CREATE TABLE thread_spawn_edges(child_thread_id TEXT PRIMARY KEY); INSERT INTO threads VALUES('primary','vscode'),('child','{\"subagent\":{\"thread_spawn\":{}}}'),('guardian','{\"subagent\":{\"other\":\"guardian\"}}'),('stale','vscode'); INSERT INTO thread_spawn_edges VALUES('child');",NULL,NULL,NULL)==SQLITE_OK,"activity fixture state");
    Check(sqlite3_exec(history,"CREATE TABLE thread_turns(thread_id TEXT,status TEXT,rollout_ordinal INTEGER); INSERT INTO thread_turns VALUES('primary','inProgress',1),('child','completed',1),('child','inProgress',2),('guardian','inProgress',1),('stale','inProgress',1);",NULL,NULL,NULL)==SQLITE_OK,"activity fixture history");
    int ready[2],release[2];Check(pipe(ready)==0&&pipe(release)==0,"activity lock pipes");
    char *paths[3];int index=0;
    for(NSString *tid in @[@"primary",@"child",@"guardian"])paths[index++]=strdup([[dir stringByAppendingPathComponent:[tid stringByAppendingString:@".lock"]] fileSystemRepresentation]);
    pid_t child=fork();Check(child>=0,"activity lock process");
    if(child==0){
        close(ready[0]);close(release[1]);int fds[3];
        for(int i=0;i<3;i++){
            fds[i]=open(paths[i],O_CREAT|O_RDWR,0600);
            struct flock lock={0};lock.l_type=F_WRLCK;lock.l_whence=SEEK_SET;
            if(fds[i]<0||fcntl(fds[i],F_SETLK,&lock)<0)_exit(2);
        }
        char signal='1';write(ready[1],&signal,1);close(ready[1]);read(release[0],&signal,1);
        for(int j=0;j<3;j++)close(fds[j]);close(release[0]);_exit(0);
    }
    close(ready[1]);close(release[0]);char signal=0;Check(read(ready[0],&signal,1)==1,"activity locks ready");close(ready[0]);
    sqlite3_exec(state,"INSERT INTO thread_spawn_edges VALUES('guardian')",NULL,NULL,NULL);
    [store refreshAgents];Check(store.activeAgents==2&&store.lifetimeAgents==1,"primary and child count once; guardian and stale unlocked turn excluded");
    sqlite3_exec(history,"INSERT INTO thread_turns VALUES('child','completed',3)",NULL,NULL,NULL);
    [store refreshAgents];Check(store.activeAgents==1,"latest completed child overrides older in-progress turn despite held lock");
    write(release[1],&signal,1);close(release[1]);int status=0;waitpid(child,&status,0);Check(WIFEXITED(status)&&WEXITSTATUS(status)==0,"lock process exits cleanly");
    for(int i=0;i<3;i++)free(paths[i]);
    [store refreshAgents];Check(store.activeAgents==0&&store.lifetimeAgents==1,"released lock removes stale in-progress primary and lifetime stays unchanged");
}
@interface WidgetTestTask : NSObject
@property BOOL terminated;
@end
@implementation WidgetTestTask
- (BOOL)isRunning{return !self.terminated;}
- (void)terminate{self.terminated=YES;}
@end

static void CheckConnectionRecovery(void) {
    LiveUsageClient *client=[LiveUsageClient new];
    client.outputPipe=[NSPipe pipe];
    NSFileHandle *old=client.outputPipe.fileHandleForReading;
    WidgetTestTask *task=[WidgetTestTask new];
    client.task=(NSTask *)task;
    client.initialized=YES;
    client.rateLimitRequestIDs=[NSMutableSet setWithObject:@6];
    client.lastRequestAt=NSDate.date.timeIntervalSince1970-21;
    __block int updates=0;
    client.usageHandler=^(double remaining,double reset,NSInteger bank){updates++;};
    NSData *reply=[@"{\"id\":6,\"result\":{\"rateLimits\":{\"primary\":{\"windowDurationMins\":10080,\"usedPercent\":22,\"resetsAt\":4102444800}}}}\n" dataUsingEncoding:NSUTF8StringEncoding];
    [client requestUsage];
    Check(task.terminated&&!client.outputPipe&&!client.rateLimitRequestIDs.count,"timeout retires pending requests");
    [client deliverData:reply fromHandle:old];
    client.task=(NSTask *)[WidgetTestTask new];client.outputPipe=[NSPipe pipe];client.outputBuffer=[NSMutableData data];
    [client.rateLimitRequestIDs addObject:@6];
    [client deliverData:reply fromHandle:old];
    Check(updates==0&&client.rateLimitRequestIDs.count==1,"stale replies never satisfy reused IDs");
    [client deliverData:reply fromHandle:client.outputPipe.fileHandleForReading];
    Check(updates==1,"new pipe accepted");
    [client consumeMessage:@{@"id":NSNull.null}];
    [client consumeMessage:@{@"id":@"bad"}];
    Check(!client.initialized,"invalid IDs ignored");
    [client stop];Check(!client.outputPipe,"stop retires the connection");
}
static void CheckLegacyRecovery(NSString *dir) {
    NSString *target=[dir stringByAppendingPathComponent:@"target.sqlite"];
    LegacyTokenHistoryPath=[dir stringByAppendingPathComponent:@"legacy.sqlite"];
    TokenHistoryPath=[dir stringByAppendingPathComponent:@"recovery.sqlite"];
    Check(symlink(target.fileSystemRepresentation,LegacyTokenHistoryPath.fileSystemRepresentation)==0,"legacy link fixture");
    TokenHistoryStore *store=[TokenHistoryStore new];
    sqlite3_close(store.codexStateDatabase);
    sqlite3 *db=NULL;sqlite3_open(":memory:",&db);store.codexStateDatabase=db;
    sqlite3_exec(db,"CREATE TABLE threads(id TEXT,rollout_path TEXT)",NULL,NULL,NULL);
    sqlite3_exec(store.database,"INSERT INTO response_usage VALUES('before','t',1,40),('after','t',4102444800,20)",NULL,NULL,NULL);
    Check([store currentMeteredTokenTotal]==-1&&store.sampleComplete,"dangling link retains unknown lifetime");
    Check([store averageTokensPerMinuteOver:60 lifetimeTokens:-1 now:2]==40,"rates survive unreadable history");
    sqlite3 *legacy=NULL;sqlite3_open(target.fileSystemRepresentation,&legacy);
    sqlite3_exec(legacy,"CREATE TABLE meter_state(singleton INTEGER,total_tokens INTEGER);INSERT INTO meter_state VALUES(1,500)",NULL,NULL,NULL);
    sqlite3_close(legacy);
    Check([store currentMeteredTokenTotal]==520,"restored history preserves cutover");
    store=nil;
    TokenHistoryPath=[dir stringByAppendingPathComponent:@"capture.sqlite"];
    store=[TokenHistoryStore new];
    Check(unlink(LegacyTokenHistoryPath.fileSystemRepresentation)==0,"remove only temporary link");
    sqlite3_stmt *q=NULL;
    sqlite3_prepare_v2(store.database,"SELECT baseline FROM meter_state",-1,&q,NULL);
    Check(sqlite3_step(q)==SQLITE_ROW&&sqlite3_column_int64(q,0)==500,"legacy captured before first poll");
    sqlite3_finalize(q);
    puts("PASS: delayed replies, reused IDs, dangling legacy link, retries, preserved cutover and early capture");
}

static void CheckInPlaceRewrite(NSString *dir, NSString *stamp, double at) {
    TokenHistoryPath=[dir stringByAppendingPathComponent:@"rewrites.sqlite"];
    NSString *path=[dir stringByAppendingPathComponent:@"same-size.jsonl"];
    NSMutableData *file=[NSMutableData data];
    for(NSString *rid in @[@"first",@"oldid",@"final"]){
        [file appendData:Event(@"owner",rid,100,stamp)];
        [file appendBytes:"\n" length:1];
    }
    Check([file writeToFile:path atomically:YES],"write rewrite fixture");

    // Simulate an upgrade with a legacy offset already at EOF and a previously counted ID.
    sqlite3 *old=NULL;struct stat original;
    Check(stat(path.fileSystemRepresentation,&original)==0 && sqlite3_open(TokenHistoryPath.fileSystemRepresentation,&old)==SQLITE_OK,"open prior cursor fixture");
    char *seed=sqlite3_mprintf("CREATE TABLE rollout_cursors(thread_id TEXT PRIMARY KEY,path TEXT,inode INTEGER,offset INTEGER);"
        "INSERT INTO rollout_cursors VALUES('owner',%Q,%lld,%lld);"
        "CREATE TABLE response_usage(response_id TEXT PRIMARY KEY,thread_id TEXT NOT NULL,at REAL NOT NULL,tokens INTEGER NOT NULL);"
        "INSERT INTO response_usage VALUES('first','owner',%.3f,100);",
        path.UTF8String,(long long)original.st_ino,(long long)original.st_size,at);
    Check(sqlite3_exec(old,seed,NULL,NULL,NULL)==SQLITE_OK,"seed old cursor and usage");
    sqlite3_free(seed);sqlite3_close(old);
    TokenHistoryStore *store=[TokenHistoryStore new];
    Check([store ingestRollout:path owner:@"owner"],"read initial file");
    Check([store averageTokensPerMinuteOver:60 lifetimeTokens:0 now:at]==300,"initial three responses");
    store=nil;
    int fd=open(path.fileSystemRepresentation,O_RDWR);
    struct stat before,after;
    Check(fd>=0 && fstat(fd,&before)==0,"stat original rollout");
    NSRange middle=[file rangeOfData:[@"oldid" dataUsingEncoding:NSUTF8StringEncoding] options:0 range:NSMakeRange(0,file.length)];
    Check(middle.location!=NSNotFound,"locate same-length ID");
    struct timespec times[]={before.st_atimespec,before.st_mtimespec};
    usleep(2000); // Make the metadata transition distinct even on a fast fixture.
    Check(pwrite(fd,"newid",5,middle.location)==5 && futimens(fd,times)==0,"rewrite middle and restore mtime");
    Check(fstat(fd,&after)==0 && before.st_ino==after.st_ino && before.st_size==after.st_size &&
          before.st_mtimespec.tv_sec==after.st_mtimespec.tv_sec && before.st_mtimespec.tv_nsec==after.st_mtimespec.tv_nsec,"same file, size and modification time");
    close(fd);
    store=[TokenHistoryStore new];
    Check([store ingestRollout:path owner:@"owner"] &&
          [store averageTokensPerMinuteOver:60 lifetimeTokens:0 now:at]==400,
          "equal-length rewrite after restart counts new middle response exactly once");
    int changes=sqlite3_total_changes(store.database);
    Check([store ingestRollout:path owner:@"owner"] && sqlite3_total_changes(store.database)==changes,
          "repeated unchanged poll has no writes");
    fd=open(path.fileSystemRepresentation,O_RDWR);
    Check(fd>=0 && pwrite(fd,"again",5,middle.location)==5,"second in-place rewrite");
    close(fd);
    Check([store ingestRollout:path owner:@"owner"] &&
          [store averageTokensPerMinuteOver:60 lifetimeTokens:0 now:at]==500,
          "equal-length rewrite during run counts once");
    store=nil;store=[TokenHistoryStore new];
    Check([store ingestRollout:path owner:@"owner"] && sqlite3_total_changes(store.database)==0 &&
          [store averageTokensPerMinuteOver:60 lifetimeTokens:0 now:at]==500,"saved cursor avoids writes after restart");
    Check(truncate(path.fileSystemRepresentation,0)==0 && [store ingestRollout:path owner:@"owner"],
          "empty truncation resets the saved position");
    [file replaceBytesInRange:middle withBytes:"fresh" length:5];
    Check([file writeToFile:path atomically:NO] && stat(path.fileSystemRepresentation,&after)==0 &&
          after.st_ino==before.st_ino && after.st_size==before.st_size,"refill the same file to its old length");
    Check([store ingestRollout:path owner:@"owner"] &&
          [store averageTokensPerMinuteOver:60 lifetimeTokens:0 now:at]==600,"refill counts only the new ID");
    puts("PASS: prior cursor upgrade, same inode and length, changed middle, restored mtime, restart, dedup, idle writes and truncation");
}

int main(void) {
    @autoreleasepool {
        __block BOOL errorReported=NO;
        LiveUsageClient *client=[LiveUsageClient new];
        client.rateLimitRequestIDs=[NSMutableSet setWithObject:@6];
        client.errorHandler=^(NSString *message){errorReported=message.length>0;};
        [client consumeMessage:@{@"id":@6,@"error":@{@"message":@"expired authentication"}}];
        Check(errorReported&&client.rateLimitRequestIDs.count==0,"account errors clear pending requests and report failure");
        NSTimeInterval now=1792949400;
        NSDictionary *window=@{@"windowDurationMins":@10080,@"usedPercent":@16,@"resetsAt":@1793514021};
        NSDictionary *account=@{@"rateLimits":@{@"primary":@{@"windowDurationMins":@300},@"secondary":window},@"rateLimitResetCredits":@{@"availableCount":@2}};
        NSDictionary *weekly=WeeklyAccountSnapshot(account,now);
        Check([weekly[@"remaining"] intValue]==84&&[weekly[@"bank"] intValue]==2,"weekly window can be secondary and bank shares its snapshot");
        Check(!WeeklyAccountSnapshot(account,1793514022),"expired reset must not appear current");
        Check(!WeeklyAccountSnapshot(@{@"rateLimits":@{@"primary":@{@"windowDurationMins":@10080,@"usedPercent":@101,@"resetsAt":@1793514021}}},now),"invalid usage rejected");
        Check([ActivityColor(999999,NO) isEqual:AccentForUsageBand(UsageBandGreen)],"below1M tokens per minute is green");
        Check([ActivityColor(1000000,NO) isEqual:AccentForUsageBand(UsageBandYellow)],"1M begins yellow");
        Check([ActivityColor(9999999,NO) isEqual:AccentForUsageBand(UsageBandYellow)],"below10M stays yellow");
        Check([ActivityColor(10000000,NO) isEqual:AccentForUsageBand(UsageBandRed)],"10M begins red");
        Check([ActivityColor(100000000,NO) isEqual:AccentForUsageBand(UsageBandRed)],"100M remains red");
        for (NSNumber *n in @[@0,@1,@9]) Check([ActivityColor(n.doubleValue,YES) isEqual:AccentForUsageBand(UsageBandGreen)],"idle and fewer than10 agents are green");
        for (NSNumber *n in @[@10,@99]) Check([ActivityColor(n.doubleValue,YES) isEqual:AccentForUsageBand(UsageBandYellow)],"10 through99 agents are yellow");
        for (NSNumber *n in @[@100,@1000,@2000]) Check([ActivityColor(n.doubleValue,YES) isEqual:AccentForUsageBand(UsageBandRed)],"100 or more agents are red");
        Check(GaugeFraction(1000,YES)==1&&GaugeFraction(2000,YES)==1,"agent arc caps at1000");
        for (NSNumber *n in @[@0,@1,@9,@10,@99,@100,@1000]) Check(fabs(GaugeValueAtFraction(GaugeFraction(n.doubleValue,YES),YES)-n.doubleValue)<1e-8,"agent log scale and zone inverse agree through1000");
        Check(GaugeFraction(0,NO)==0&&GaugeFraction(-1,NO)==0&&GaugeFraction(NAN,NO)==0,"zero negative and unavailable rates don't fill gauge");
        Check(GaugeFraction(100000000,NO)==1&&GaugeFraction(200000000,NO)==1,"100M caps the arc but not numeric readout");
        Check(GaugeFraction(658000,NO)<GaugeFraction(1000000,NO),"sample658K belongs in green");
        Check(fabs((GaugeFraction(100000000,NO)-GaugeFraction(10000000,NO))-(GaugeFraction(10000000,NO)-GaugeFraction(1000000,NO)))<0.02,"upper decades use nearly equal logarithmic spans with a zero origin");
        Check([CompactTokenRate(999999) isEqual:@"999K"]&&[CompactTokenRate(9999999) isEqual:@"9.9M"],"compact values must not round across a zone boundary");
        NSString *stamp=@"2026-10-25T17:30:00.000Z";
        NSDictionary *record=ParseUsageRecord(Event(@"child",@"r1",1200,stamp),@"child");
        Check([record[@"tokens"] intValue]==1200,"sum total once without adding cached or reasoning components");
        Check(!ParseUsageRecord(Event(@"parent",@"copied",4000,stamp),@"child"),"copied parent record rejected");
        Check(!ParseUsageRecord(Event(@"child",@"bad",-5,stamp),@"child"),"negative usage rejected");
        NSString *dir=[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        CheckConnectionRecovery();
        CheckLegacyRecovery(dir);
        CheckInPlaceRewrite(dir,stamp,[record[@"at"] doubleValue]);
        TokenHistoryPath=[dir stringByAppendingPathComponent:@"meter.sqlite"];
        TokenHistoryStore *store=[TokenHistoryStore new];
        NSString *rollout=[dir stringByAppendingPathComponent:@"child.jsonl"];
        NSMutableData *lines=[NSMutableData data];
        for(NSData *e in @[Event(@"parent",@"copied",4000,stamp),Event(@"child",@"r1",1200,stamp),Event(@"child",@"r1",1200,stamp)]){[lines appendData:e];[lines appendBytes:"\n" length:1];}
        NSData *partial=Event(@"child",@"r2",300,stamp);[lines appendData:partial];
        [lines writeToFile:rollout atomically:YES];
        Check([store ingestRollout:rollout owner:@"child"],"initial ingestion succeeds");
        double at=[record[@"at"] doubleValue];
        Check([store averageTokensPerMinuteOver:60 lifetimeTokens:0 now:at]==1200,"duplicate and foreign records excluded; own first child included");
        int partialChanges=sqlite3_total_changes(store.database);
        Check([store ingestRollout:rollout owner:@"child"]&&sqlite3_total_changes(store.database)==partialChanges,"unchanged partial tail skips writes");
        NSFileHandle *f=[NSFileHandle fileHandleForWritingAtPath:rollout];[f seekToEndOfFile];[f writeData:[@"\n" dataUsingEncoding:NSUTF8StringEncoding]];[f closeFile];
        Check([store ingestRollout:rollout owner:@"child"],"partial line can complete");
        Check([store averageTokensPerMinuteOver:60 lifetimeTokens:0 now:at]==1500,"partial line counted once when completed");
        int changes=sqlite3_total_changes(store.database);
        Check([store ingestRollout:rollout owner:@"child"]&&sqlite3_total_changes(store.database)==changes,"unchanged file skips writes");
        Check(fabs([store averageTokensPerMinuteOver:3600 lifetimeTokens:0 now:at]-25)<1e-7&&fabs([store averageTokensPerMinuteOver:86400 lifetimeTokens:0 now:at]-1500.0/1440)<1e-7,"hour and day windows");
        store=nil;store=[TokenHistoryStore new];
        Check([store ingestRollout:rollout owner:@"child"]&&[store averageTokensPerMinuteOver:60 lifetimeTokens:0 now:at]==1500,"restart does not recount response IDs");
        Check([store averageTokensPerMinuteOver:60 lifetimeTokens:0 now:at+60]==0,"window excludes exact lower boundary");
        [lines setLength:0];[lines appendData:Event(@"child",@"r3",200,stamp)];[lines appendBytes:"\n" length:1];[lines writeToFile:rollout atomically:YES];
        Check([store ingestRollout:rollout owner:@"child"]&&[store averageTokensPerMinuteOver:60 lifetimeTokens:0 now:at]==1700,"rotated file rescanned with response deduplication");
        Check(WriterLockState(@"nonexistent-test-thread",dir)==0,"missing writer lock means inactive");
        Check(ShouldCountActiveThread(@"vscode",NO),"active primary Codex chat must count without a spawn edge");
        Check(ShouldCountActiveThread(@"cli",NO),"local CLI primary is eligible");
        Check(ShouldCountActiveThread(@"{\"subagent\":{\"thread_spawn\":{}}}",YES),"spawned child remains eligible");
        Check(!ShouldCountActiveThread(@"{\"subagent\":{\"other\":\"guardian\"}}",NO),"internal guardian is excluded");
        Check(!ShouldCountActiveThread(@"{\"subagent\":{\"other\":\"guardian\"}}",YES),"guardian cannot count even with a stale edge");
        Check(!ShouldCountActiveThread(@"{\"subagent\":\"review\"}",NO),"other internal subagent work is excluded");
        CheckAgentActivity(store,dir);
        store=nil;[NSFileManager.defaultManager removeItemAtPath:dir error:nil];
        puts("PASS: account snapshot, error handling, log scale, owned response dedup, partial append, restart, window boundary, rotation, missing lock");
        return RunSelfTest();
    }
}
