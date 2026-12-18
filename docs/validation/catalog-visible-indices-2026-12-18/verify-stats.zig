const std = @import("std");
const hz = @import("harnessz");
fn num(v: std.json.Value) !f64 { return switch (v) { .integer => |n| @floatFromInt(n), .float => |n| n, else => error.ExpectedNumber }; }
fn str(v: std.json.Value) []const u8 { return v.string; }
pub fn main(init: std.process.Init) !void {
 var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa); defer args.deinit(); _ = args.next();
 const path = args.next() orelse return error.MissingPath;
 const data = try std.Io.Dir.cwd().readFileAlloc(init.io,path,init.gpa,.limited(4*1024*1024)); defer init.gpa.free(data);
 const p = try std.json.parseFromSlice(std.json.Value,init.gpa,data,.{}); defer p.deinit(); const root=p.value.object;
 var count:usize=0;
 for(root.get("cases").?.array.items) |cv| {
  const c=cv.object; var old=std.ArrayList(f64).empty;var new=std.ArrayList(f64).empty;var orss=std.ArrayList(f64).empty;var nrss=std.ArrayList(f64).empty;
  defer old.deinit(init.gpa);defer new.deinit(init.gpa);defer orss.deinit(init.gpa);defer nrss.deinit(init.gpa);
  for(root.get("samples").?.array.items) |sv| {
   const s=sv.object;const row=s.get("report").?.object.get("rows").?.array.items[0].object;
   if(!std.mem.eql(u8,str(c.get("case").?),str(row.get("case").?)) or !std.mem.eql(u8,str(c.get("mode").?),str(row.get("mode").?)))continue;
   const optical=row.get("query").?.object.get("opsz").?;const is_null=std.mem.eql(u8,str(c.get("opsz").?),"null");if((optical==.null)!=is_null)continue;
   const t=try num(row.get("ns_per_query").?);const rss=try num(s.get("rss_bytes").?);
   if(std.mem.eql(u8,str(s.get("variant").?),"base")){try old.append(init.gpa,t);try orss.append(init.gpa,rss);}else{try new.append(init.gpa,t);try nrss.append(init.gpa,rss);}
  }
  if(old.items.len!=7 or new.items.len!=7)return error.WrongSampleCount;
  const a=hz.stats.median(f64,old.items);const b=hz.stats.median(f64,new.items);const x=hz.stats.median(f64,orss.items);const y=hz.stats.median(f64,nrss.items);
  const rss=c.get("rss_median").?.object;
  if(a!=try num(c.get("base_median").?) or b!=try num(c.get("candidate_median").?) or x!=try num(rss.get("base").?) or y!=try num(rss.get("candidate").?))return error.MedianMismatch;
  if(b>a*1.02 or y>x*1.05)return error.Regression;
  count+=1;
 }
 std.debug.print("harnessz verified {d} catalog case medians and time/RSS gates\n",.{count});
}
