package Succession::Audit::Report;

use strict;
use warnings;
use utf8;
use URI::Escape qw(uri_escape_utf8);
use Exporter 'import';
our @EXPORT_OK = qw(render_report);

# Escape external labels and values for both GitHub Markdown and HTML export.
sub text {
  my ($value) = @_;
  $value //= '';
  $value =~ s/&/&amp;/g;
  $value =~ s/</&lt;/g;
  $value =~ s/>/&gt;/g;
  $value =~ s/([\\`*_{}\[\]()#!|])/\\$1/g;
  $value =~ s/[\r\n]+/ /g;
  return $value;
}

sub code {
  my ($value) = @_;
  $value =~ s/[^A-Z0-9_]/?/g;
  return "`$value`";
}

sub entity {
  my ($data, $qid) = @_;
  return text($qid || 'not recorded') unless ($qid // '') =~ /^Q\d+$/;
  my $name = $data->{entities}{$qid}{name};
  return '[' . text($name ? "$name ($qid)" : $qid) . "](https://www.wikidata.org/wiki/$qid)";
}

sub person {
  my ($data, $id) = @_;
  my $p = $data->{people}{$id // ''} // {};
  my $label = text(($p->{name} || 'Person') . ' (DB ' . ($id // '?') . ')');
  my $slug = $p->{slug} // '';
  return $slug =~ /^[a-z0-9-]+$/
    ? "[$label](https://lineofsuccession.co.uk/p/$slug)" : $label;
}

sub entities {
  my ($data, $qids) = @_;
  return join(', ', map { entity($data, $_) } grep { length } split /\|/, ($qids // '')) || 'none listed';
}

sub people {
  my ($data, $ids) = @_;
  return join(', ', map { person($data, $_) } grep { length } split /\|/, ($ids // '')) || 'none';
}

my %sections = (
  conflicts => ['Check conflicting relationships or dates', 0],
  updates => ['Review suggested record updates', 1],
  children => ['Review children missing from the database', 2],
  information => ['Information — no automatic change needed', 3],
);

sub section {
  my ($kind) = @_;
  return 'information' if $kind =~ /^(?:CHILD_P40_NONBIO|CHILD_CREATED_UNIQUE|CHILD_PARENT_SET_UNIQUE)$/;
  return 'children' if $kind =~ /^(?:CHILD_NOT_IN_DB|CHILD_CREATE_AMBIGUOUS|CHILD_CREATE_NO_PARENTS)$/;
  return 'updates' if $kind =~ /^(?:MISSING_DEATH|MISSING_WP_LINK|QID_REDIRECT_NORMALIZED|PARENT_SET_UNIQUE|CHILD_PARENT_MISSING)$/;
  return 'conflicts';  # Unknown future kinds remain visible for manual review.
}

sub commands {
  my ($id, $auto) = @_;
  return '' unless ($id // '') =~ /^\d+$/;
  my $base = "perl -ISuccession/lib bin/audit_wikidata_relations --id $id --no-time-filter --no-audit";
  my $out = "\nRecheck this person (no database writes):\n\n    $base";
  $out .= " --auto $auto" if $auto;
  $out .= "\n\n";
  if ($auto) {
    $out .= "\nAfter verifying the source, apply this category for this person:\n\n    $base --auto $auto --apply\n\n";
  }
  return $out;
}

sub finding {
  my ($data, $row) = @_;
  my ($kind, $id, $qid, $detail, $expected, $current) = @{$row}{qw(kind person_id qid detail expected current)};
  my $body = '### ' . person($data, $id) . "\n\n";
  $body .= '**Source:** ' . entity($data, $qid) . ' · **Finding:** ' . code($kind) . "\n\n";
  my $auto;
  if ($kind eq 'MISSING_DEATH') {
    $body .= 'Database death date: **not recorded**. Wikidata suggests **' . text($detail) . "**. Verify the death claim and its references before applying.\n";
    $auto = $kind;
  } elsif ($kind eq 'MISSING_WP_LINK') {
    my $article = text($detail);
    if (($detail // '') =~ m{\Ahttps://en\.wikipedia\.org/wiki/\S+\z}) {
      my $url = uri_escape_utf8($detail, '^A-Za-z0-9:/%._~-');
      $article = "[View the suggested English Wikipedia article]($url)";
    }
    $body .= 'Database Wikipedia link: **not recorded**. ' . $article . ". Check that it describes the same person.\n";
    $auto = $kind;
  } elsif ($kind eq 'DEATH_MISMATCH') {
    $body .= 'Database death year: **' . text($expected) . '**. Wikidata death year: **' . text($detail) . "**. Check references on both sources and correct the one that is wrong.\n";
  } elsif ($kind eq 'QID_REDIRECT_NORMALIZED') {
    $body .= 'Stored Wikidata ID redirects to ' . entity($data, $detail) . ". Confirm the identity before updating the ID.\n";
    $auto = $kind;
  } elsif ($kind eq 'PARENT_NOT_WD') {
    $body .= 'Database parent: ' . person($data, $current) . '. Wikidata parents: ' . entities($data, $detail)
      . '. Matching database candidates: ' . people($data, $expected) . ". Verify the lineage before changing either source.\n";
  } elsif ($kind eq 'PARENT_SET_UNIQUE') {
    $body .= 'Database parent: **not set**. The only Wikidata parent found in the database is ' . person($data, $expected) . ". Verify that this is the branch to follow.\n";
    $auto = $kind;
  } elsif ($kind eq 'PARENT_NOT_IN_DB' || $kind eq 'PARENT_AMBIGUOUS_BOTH_IN_DB') {
    $body .= 'Database parent: **not set**. Wikidata parents: ' . entities($data, $detail)
      . '. Database candidates: ' . people($data, $expected) . ". Review which parent belongs in this lineage; add a missing parent first if necessary.\n";
  } elsif ($kind eq 'CHILD_OF_OTHER_PARENTS') {
    $body .= 'The parent lists ' . entity($data, $detail) . ' as a child. ';
    $body .= length($expected // '')
      ? 'The child lists ' . entities($data, $expected) . ' as its parents, without naming this person. '
      : 'The child has no P22/P25 parent claims. Missing claims do not prove that the relationship is wrong. ';
    $body .= "Compare the parent's P40 claim with the child's P22/P25 claims and their references. Add or correct Wikidata claims if the evidence supports it.\n";
  } elsif ($kind eq 'CHILD_PARENT_MISMATCH') {
    $body .= 'Child: ' . person($data, $detail) . '. Database parent: ' . person($data, $expected)
      . '. Audited parent: ' . person($data, $current) . ". Review both relationships before changing the database.\n";
  } elsif ($kind eq 'CHILD_PARENT_MISSING') {
    $body .= 'Child: ' . person($data, $detail) . ". Its database parent is not set. Verify the child's Wikidata parents and choose the appropriate lineage.\n";
    $auto = 'CHILD_PARENT_SET_UNIQUE';
  } elsif ($kind eq 'CHILD_P40_NONBIO') {
    $body .= 'Child: ' . entity($data, $detail) . ". Wikidata qualifies this relationship with P1039; the audit excludes it from biological-child checks. No database fix is proposed.\n";
  } elsif ($kind eq 'CHILD_CREATED_UNIQUE') {
    $body .= 'Child record created with parent ' . person($data, $detail) . ". Review its dates, title and family order.\n";
  } elsif ($kind eq 'CHILD_PARENT_SET_UNIQUE') {
    $body .= 'Child parent was set to ' . person($data, $expected) . ". Review the resulting lineage.\n";
  } else {
    $body .= 'Unrecognised finding; review the raw values: detail=' . text($detail)
      . ', expected=' . text($expected) . ', current=' . text($current) . ".\n";
  }
  $body .= commands($id, $data->{apply} || section($kind) eq 'information' ? undef : $auto)
    unless section($kind) eq 'information';
  return $body;
}

sub render_report {
  my ($data) = @_;
  die "Unsupported audit report schema\n" unless ($data->{schema_version} // 0) == 1;
  die "Incomplete audit report\n" unless ref($data->{stats}) eq 'HASH'
    && ref($data->{findings}) eq 'ARRAY' && ref($data->{people}) eq 'HASH' && ref($data->{entities}) eq 'HASH';
  my $stats = $data->{stats};
  my $errors = $stats->{fetch_errors} // [];
  my $partial = ($stats->{stop_reason} // '') ne 'complete' || @$errors;
  my (%groups, %counts);
  for my $row (@{ $data->{findings} }) {
    my $group = section($row->{kind});
    push @{ $groups{$group} }, $row;
    $counts{$row->{kind}}++;
  }
  my $total = @{ $data->{findings} };
  my $info = @{ $groups{information} // [] };
  my %children;
  push @{ $children{$_->{detail}} }, $_ for @{ $groups{children} // [] };
  my $out = "# Wikidata relations audit\n\n";
  $out .= '**' . ($partial ? 'PARTIAL AUDIT' : 'Completed this batch') . '** · ' . text($data->{generated_at}) . " UTC\n\n";
  $out .= "**$total findings:** " . ($total - $info) . " to review; $info informational. "
    . scalar(keys %children) . " distinct missing-child candidates (repeated parent reports grouped below).\n\n";
  $out .= '**Coverage:** ' . ($stats->{completed} // 0) . ' person records reached the end of their checks, out of '
    . ($stats->{eligible} // '?') . ' eligible in this batch. ' . ($stats->{requests} // 0)
    . ' entity fetch attempts; request limit: ' . ($stats->{max_requests} || 'unlimited') . ".\n\n";
  $out .= "This is the scheduled batch selected by the audit-age filter, not a report of every unresolved finding in the database. Absence from this run does not mean an earlier finding has been resolved.\n\n";
  if ($partial) {
    my %reasons = (
      request_limit => 'The configured request limit was reached. Some checks were not completed; the unfinished person remains eligible for a later run.',
      rate_limit => 'Wikidata rate-limited the audit. Some checks were not completed; retry later with fewer requests or a longer delay.',
      person_limit => 'The configured person limit was reached. Other eligible people were not checked.',
    );
    $out .= '> ' . ($reasons{$stats->{stop_reason}} // 'Some Wikidata fetches failed; the affected checks could not be completed.') . "\n\n";
  }
  $out .= $data->{apply}
    ? "**Mode:** apply was enabled. Findings describe observations made before optional fixes; check confirmation entries and re-audit before making further changes.\n\n"
    : '**Mode:** report only; no data fixes were applied. Audit timestamps ' . ($data->{audit_timestamps} ? 'were updated.' : 'were not updated.') . "\n\n";
  $out .= "Commands below run from the checkout root and use your configured `SUCC_DB_PATH` or `SUCC_DSN`. Rechecks bypass the seven-day filter and disable audit timestamp writes. Apply commands write only the named category for the selected person.\n\n";
  $out .= '- ' . code($_) . ': **' . $counts{$_} . "**\n" for sort keys %counts;
  $out .= "\nNo findings in the completed checks.\n" unless $total;

  if (@$errors) {
    $out .= "\n## Fetches to retry (" . scalar(@$errors) . ")\n\n";
    my %retry;
    for my $error (@$errors) {
      $out .= '- ' . entity($data, $error->{qid}) . ' while checking ' . person($data, $error->{person_id})
        . ': ' . text($error->{error}) . "\n";
      $retry{$error->{person_id}} = 1;
    }
    $out .= commands($_, undef) for sort { $a <=> $b } keys %retry;
  }
  for my $group (sort { $sections{$a}[1] <=> $sections{$b}[1] } keys %groups) {
    $out .= "\n## $sections{$group}[0]\n\n";
    if ($group eq 'children') {
      $out .= "Check the child's identity, dates, parents and relevance to the succession dataset before adding a record. Biological children listed on Wikidata are not necessarily eligible for succession.\n\n";
      for my $qid (sort { ($data->{entities}{$a}{name} // $a) cmp ($data->{entities}{$b}{name} // $b) } keys %children) {
        my $child = $data->{entities}{$qid} // {};
        $out .= '### ' . entity($data, $qid) . "\n\n";
        $out .= '**Born:** ' . text($child->{born} // 'not recorded') . ' · **Died:** ' . text($child->{died} // 'not recorded') . "\n\n";
        my %seen;
        my @rows = grep { !$seen{$_->{person_id}}++ } @{ $children{$qid} };
        $out .= '**Reported under:** ' . join('; ', map { person($data, $_->{person_id}) . ' · ' . entity($data, $_->{qid}) } @rows) . "\n\n";
        $out .= '**Child lists these parents:** ' . entities($data, join('|', @{ $child->{parents} // [] })) . "\n\n";
        my %kinds = map { $_->{kind} => 1 } @{ $children{$qid} };
        $out .= '**Findings:** ' . join(', ', map { code($_) } sort keys %kinds) . "\n";
        $out .= "\nAutomatic creation could not choose a unique parent. Choose the appropriate branch manually.\n" if $kinds{CHILD_CREATE_AMBIGUOUS} || $kinds{CHILD_CREATE_NO_PARENTS};
        $out .= commands($_->{person_id}, undef) for @rows;
        $out .= "\nAfter review, the existing `CHILD_CREATE_FROM_WD` option can import children with a unique database parent. It applies to **all missing children of the selected parent**, so review that parent's entire list before using it with `--apply`.\n";
      }
    } else {
      $out .= finding($data, $_) for sort {
        $a->{kind} cmp $b->{kind} || ($a->{person_id} // 0) <=> ($b->{person_id} // 0)
      } @{ $groups{$group} };
    }
  }
  return $out;
}

1;
