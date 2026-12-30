use strict;
use warnings;
use utf8;
use Test::More;
use File::Temp qw(tempdir);
use FindBin;
use IPC::Open3;
use Symbol qw(gensym);
use JSON::MaybeXS qw(encode_json decode_json);
use Text::Markdown qw(markdown);
use Succession::Schema;
use Succession::Audit::Report qw(render_report);

my $root = "$FindBin::Bin/../..";
my $dir = tempdir(CLEANUP => 1);
my $schema = Succession::Schema->connect("dbi:SQLite:dbname=$dir/test.sqlite", '', '', { sqlite_unicode => 1 });
$schema->deploy;
for my $id (1 .. 4) {
  my $p = $schema->resultset('Person')->create({
    id => $id, born => '1800-01-01', died => $id == 3 ? '2025-01-01' : undef,
    parent => $id == 1 ? undef : 1, sex => 'm', wikidata_qid => "Q$id", slug => "person-$id",
  });
  $p->add_to_titles({ title => "Database person $id", is_default => 1 });
}

# Substitute the HTTP boundary in subprocesses: tests never contact Wikidata
# and all writes go to a disposable database, including the apply-mode check.
write_file("$dir/AuditFixture.pm", <<'PERL');
package AuditFixture;
use Succession::WikiData::Entity;
use JSON::MaybeXS qw(decode_json);
open my $fh, '<:raw', $ENV{AUDIT_FIXTURE} or die $!;
local $/;
my $fixtures = decode_json(<$fh>);
no warnings 'redefine';
*Succession::WikiData::Entity::from_qid = sub {
  my ($qid) = @_;
  die "RATE_LIMIT: fixture 429\n" if $ENV{AUDIT_FAILURE} && $ENV{AUDIT_FAILURE} eq 'rate';
  die "HTTP 503 fixture unavailable\n" if $ENV{AUDIT_FAILURE} && $qid eq $ENV{AUDIT_FAILURE};
  die "Unexpected request for $qid\n" unless $fixtures->{$qid};
  return bless { qid => $qid, %{ $fixtures->{$qid} } }, 'AuditFixture::Entity';
};
package AuditFixture::Entity;
sub qid { $_[0]{qid} }
sub redirected_from { undef }
sub label_en { $_[0]{name} }
sub birth_date { $_[0]{born} }
sub death_date { $_[0]{died} }
sub enwiki_url { $_[0]{wikipedia} }
sub parent_qids { @{ $_[0]{parents} // [] } }
sub child_qids_biological { @{ $_[0]{children} // [] } }
sub child_qids_nonbio { @{ $_[0]{nonbio} // [] } }
1;
PERL
write_file("$dir/entities.json", encode_json({
  Q2 => { name => 'Anne "A", Élodie <script>alert(1)</script>', born => '1800-01-01',
    died => '2026-12-01', wikipedia => 'https://en.wikipedia.org/wiki/Anne',
    parents => ['Q1'], children => [qw(Q30 Q31 Q3)], nonbio => ['Q99'] },
  Q3 => { name => 'Existing child', parents => ['Q2'], died => '2026-01-01' },
  Q4 => { name => 'Other parent', parents => ['Q1'], children => ['Q30'] },
  Q30 => { name => 'Missing child [link](bad) | <img src=x>', born => '2020-05-06', parents => [qw(Q2 Q4)] },
  Q31 => { name => 'Unconfirmed child', parents => ['Q4'] },
}));

local $ENV{SUCC_DSN} = "dbi:SQLite:dbname=$dir/test.sqlite";
local $ENV{AUDIT_FIXTURE} = "$dir/entities.json";
local $ENV{AUDIT_FAILURE} = '';
my @audit = ($^X, "-I$root/Succession/lib", "-I$dir", '-MAuditFixture', "$root/bin/audit_wikidata_relations",
  '--no-audit', '--no-time-filter', '--sleep-ms', 0, '--max-requests', 0,
  '--id', 2, '--id', 3, '--id', 4, '--report-json', "$dir/report.json");
my ($csv, $log, $exit) = run(@audit);
is($exit, 0, 'audit succeeds against fixture entities');
like($csv, qr/^kind,person_id,qid,note,detail,expected,current\n/, 'stdout is CSV with no dry-run banner');
like($csv, qr/"Anne ""A"", Élodie <script>alert\(1\)<\/script>"/,
  'CSV quotes commas and double quotes without losing Unicode');
like($log, qr/Report-only mode.*timestamps are disabled/, 'status goes to stderr and describes timestamp writes correctly');
my $data = read_json("$dir/report.json");
is($data->{schema_version}, 1, 'structured report has a schema version');
is($data->{stats}{eligible}, 3, 'eligible coverage respects the selected people');
is($data->{stats}{completed}, 3, 'completed people are counted separately');
is($data->{stats}{stop_reason}, 'complete', 'completed batch is explicit');
is($data->{entities}{Q30}{name}, 'Missing child [link](bad) | <img src=x>', 'child name is retained from the fetched entity');
is($data->{entities}{Q30}{born}, '2020-05-06', 'child birth date is retained');
is($data->{people}{2}{slug}, 'person-2', 'report contains person-page slugs');
is($data->{people}{1}{name}, 'Database person 1', 'related database people have names');
ok(!defined $data->{people}{2}{died}, 'report contains the current database value');
ok(!defined $schema->resultset('Person')->find(2)->died, 'report-only audit leaves death date unchanged');
is($schema->resultset('Person')->search({ last_audited_datetime => { '!=' => undef } })->count, 0,
  'recheck command does not change audit timestamps');

my $md = render_report($data);
like($md, qr{https://lineofsuccession.co.uk/p/person-2}, 'person pages are linked');
like($md, qr{https://www.wikidata.org/wiki/Q30}, 'Wikidata child records are linked');
like($md, qr/1 distinct missing-child candidates/, 'same child under two parents is counted once');
is(scalar(() = $md =~ /### .*https:\/\/www.wikidata.org\/wiki\/Q30/g), 1,
  'same child has one action entry');
like($md, qr/Database death year: \*\*2025\*\*\. Wikidata death year: \*\*2026\*\*/,
  'legacy death-mismatch field order is explained correctly');
like($md, qr/Information — no automatic change needed/, 'nonbiological relationships are separated');
like($md, qr/--id 2 --no-time-filter --no-audit --auto MISSING_DEATH --apply/,
  'fix command is scoped by person and category and bypasses the time filter');
unlike($md, qr/--auto-all/, 'report never suggests blanket auto-fixes');
like($md, qr/all missing children of the selected parent/, 'child import scope is explicit');
my $html = markdown($md);
unlike($html, qr/<script>|<img src=x>|href="bad"/, 'external names cannot inject HTML or Markdown links');
like($html, qr/Élodie/, 'Unicode survives HTML export');
like($html, qr{<pre><code>perl -ISuccession/lib bin/audit_wikidata_relations},
  'commands render as copyable code blocks in standalone HTML');
like($html, qr{<li><code>MISSING_DEATH</code>: <strong>1</strong></li>},
  'finding counts render as a readable HTML list');
like($html, qr{<a href="https://en.wikipedia.org/wiki/Anne">View the suggested},
  'suggested Wikipedia article is a clickable link');

my ($out, $err, $status) = run($^X, "$root/bin/report_wikidata_audit", '--input', "$dir/report.json",
  '--output', "$dir/summary.md", '--html', "$dir/summary.html");
is($status, 0, 'report CLI writes both formats');
is($out, '', 'file output does not pollute stdout');
like(read_file("$dir/summary.html"), qr{<!doctype html>.*<html lang="en">}s,
  'downloadable HTML is a standalone document');

for my $case (
  ['request_limit', ['--max-requests', 1], ''],
  ['person_limit', ['--limit', 1], ''],
  ['rate_limit', [], 'rate'],
) {
  local $ENV{AUDIT_FAILURE} = $case->[2];
  my (undef, undef, $status) = run(@audit, @{ $case->[1] });
  is($status, 0, "$case->[0] stops gracefully");
  my $partial = read_json("$dir/report.json");
  is($partial->{stats}{stop_reason}, $case->[0], "$case->[0] is recorded");
  like(render_report($partial), qr/PARTIAL AUDIT/, "$case->[0] cannot look like a clean full audit");
}
{
  local $ENV{AUDIT_FAILURE} = 'Q30';
  my (undef, undef, $status) = run(@audit);
  is($status, 0, 'one fetch failure does not discard other results');
  my $partial = read_json("$dir/report.json");
  is(scalar(@{ $partial->{stats}{fetch_errors} }), 2, 'both failed child fetches are recorded');
  like(render_report($partial), qr/Fetches to retry/, 'failed fetches are actionable separately from findings');
  like(render_report($partial), qr/PARTIAL AUDIT/, 'fetch failures make coverage partial');
}
{
  local $ENV{AUDIT_FAILURE} = 'Q2';
  run(@audit);
  my $partial = read_json("$dir/report.json");
  is($partial->{stats}{completed}, 2, 'failed person fetch is not counted as completed');
}

run(@audit, '--auto', 'MISSING_DEATH', '--apply');
my $applied = read_json("$dir/report.json");
ok(!defined $applied->{people}{2}{died}, 'apply-mode report preserves the value before the fix');
is($schema->resultset('Person')->find(2)->died->ymd, '2026-12-01', 'chosen fix was applied to disposable database');
unlike(render_report($applied), qr/--auto MISSING_DEATH --apply/, 'apply report does not invite repeating completed fixes');

for my $kind (qw(PARENT_NOT_IN_DB PARENT_AMBIGUOUS_BOTH_IN_DB PARENT_SET_UNIQUE CHILD_PARENT_MISSING
  QID_REDIRECT_NORMALIZED CHILD_CREATED_UNIQUE CHILD_PARENT_SET_UNIQUE CHILD_CREATE_AMBIGUOUS CHILD_CREATE_NO_PARENTS NEW_UNKNOWN_KIND)) {
  my %copy = (%$data, findings => [{ kind => $kind, person_id => 2, qid => 'Q2', note => 'Fixture',
    detail => $kind eq 'QID_REDIRECT_NORMALIZED' ? 'Q30' : 3, expected => 1, current => 2 }]);
  like(render_report(\%copy), qr/\Q$kind\E/, "$kind stays visible with guidance");
}

my %clean = (%$data, findings => []);
like(render_report(\%clean), qr/0 findings/, 'empty successful batch reports zero findings');
like(render_report(\%clean), qr/not a report of every unresolved finding/, 'rotating batch is not mistaken for a resolved backlog');

write_file("$dir/errors.log", "HTTP 503 <script>bad</script>\n");
for my $case (['missing.json', 'success'], ['report.json', 'failure']) {
  my (undef, undef, $status) = run($^X, "$root/bin/report_wikidata_audit", '--input', "$dir/$case->[0]",
    '--audit-outcome', $case->[1], '--output', "$dir/failed.md", '--html', "$dir/failed.html", '--log', "$dir/errors.log");
  isnt($status, 0, 'failed or unavailable audit returns nonzero');
  like(read_file("$dir/failed.md"), qr/AUDIT FAILED/, 'failed audit still produces a visible summary');
  unlike(read_file("$dir/failed.html"), qr/<script>/, 'diagnostic logs are escaped in HTML');
}

done_testing();

sub write_file {
  my ($path, $bytes) = @_;
  open my $fh, '>:raw', $path or die $!;
  print {$fh} $bytes;
  close $fh or die $!;
}
sub read_file {
  open my $fh, '<:encoding(UTF-8)', $_[0] or die $!;
  local $/;
  return <$fh>;
}
sub read_json { return JSON::MaybeXS->new->decode(read_file($_[0])) }
sub run {
  my $err = gensym;
  my $pid = open3(my $in, my $out, $err, @_);
  close $in;
  binmode $out, ':encoding(UTF-8)';
  binmode $err, ':encoding(UTF-8)';
  local $/;
  my $stdout = <$out> // '';
  my $stderr = <$err> // '';
  waitpid $pid, 0;
  return ($stdout, $stderr, $? >> 8);
}
