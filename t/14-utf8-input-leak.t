#!perl

use strict;
use warnings;

use Test2::V0;

use HTTP::libsfparse qw( parse_dictionary parse_item );

# A field value stored as utf8 internally is downgraded into a private copy
# before it is parsed.  That copy must be released again, whether the parse
# succeeds, the value turns out to hold a wide character, or it is too large:
# a server that parses one such header per request must not grow.

# What releasing the copy must not change.

{
    my $text  = 'a=1, b="x";q=:aGk=:, c=(1 2)';
    my $field = $text;
    my $bytes = parse_dictionary($field);

    utf8::upgrade($field);

    my $chars = parse_dictionary($field);

    is $chars, $bytes, 'a utf8-flagged field parses to the same structure';
    is $chars->[1][1][1], 'x', '... whose values outlive the call';
    ok utf8::is_utf8($field), '... and the input is still flagged';
    is $field, $text, '... and unmodified';
}

{
    my $latin1 = "\"caf\x{e9}\"";
    utf8::upgrade($latin1);

    ok !eval { parse_item($latin1); 1 }, 'a character in U+0080..U+00FF is downgraded and is then a parse error';
    like $@, qr/parse error at offset 4\b/, '... reported at its byte offset';

    ok !eval { parse_item("\x{263a}"); 1 }, 'a wide character is refused';
    like $@, qr/must be a byte string/, '... with an explanation';

    my $big = 'x' x 40_000;

    ok !eval { parse_item($big); 1 }, 'an oversized byte string is refused';
    like $@, qr/field is too large/, '... as too large';

    utf8::upgrade($big);

    ok !eval { parse_item($big); 1 }, 'an oversized utf8-flagged string is refused';
    like $@, qr/field is too large/, '... as too large';
}

# Memory.  Resident set size is the one measure available without another
# prerequisite, and /proc/self/statm the one simple way to read it, so the
# rest runs where that exists.

sub rss_kb {
    open my $fh, '<', '/proc/self/statm' or return;
    my @f = split ' ', scalar <$fh>;
    return unless @f > 1 && $f[1] =~ /\A[0-9]+\z/;
    return $f[1] * 4;    # pages are 4KiB or larger; larger only makes this stricter
}

SKIP: {
    skip 'no /proc/self/statm to measure memory with', 4 unless defined rss_kb();

    # Each case feeds about 60MB through the parser.  Releasing the copy keeps
    # growth near zero; keeping it grows the process by about what was fed.
    my $limit_kb = 16 * 1024;

    my $valid = join ', ', map { sprintf 'k%04d="%s"', $_, 'x' x 60 } 1 .. 400;
    $valid = substr $valid, 0, 30_000;
    $valid =~ s/,[^,]*\z//;

    my $wide = ( 'x' x 30_000 ) . "\x{263a}";
    my $big  = 'x' x 200_000;

    my $measure = sub {
        my ( $name, $input, $upgrade, $calls, $parses ) = @_;

        utf8::upgrade($input) if $upgrade;

        my $run = sub {
            my $ok = 0;
            for ( 1 .. $_[0] ) {
                $ok++ if eval { parse_dictionary($input); 1 };
            }
            return $ok;
        };

        # Let one-off allocations happen before measuring, and check that the
        # case takes the path it is named for.
        my $warm = $run->(20);

        die "test is broken: '$name' parsed $warm of 20\n"
            unless $warm == ( $parses ? 20 : 0 );

        my $before = rss_kb();

        $run->($calls);

        return ( rss_kb() - $before, int( $calls * length($input) / 1024 ) );
    };

    # The control: the same field as a byte string never had a copy made of
    # it.  If the process grows here too, resident size is not measuring what
    # this test needs (a sanitizer's quarantine or a debugging allocator keeps
    # freed memory resident), and the checks below would mean nothing.
    my ($control) = $measure->( 'a byte string that parses', $valid, 0, 2_000, 1 );

    skip "resident size grows by ${control}KB for a byte string here, so it cannot show a leak", 4
        unless $control < $limit_kb;

    pass 'a byte string that parses (control): 2000 calls do not grow the process';

    my @case = (
        [ 'a utf8-flagged string that parses',          $valid, 1, 2_000, 1 ],
        [ 'a string refused for a wide character',      $wide,  0, 2_000, 0 ],
        [ 'a utf8-flagged string refused as too large', $big,   1, 300,   0 ],
    );

    for my $case (@case) {
        my ( $grew, $fed ) = $measure->(@$case);

        ok $grew < $limit_kb, "$case->[0]: $case->[3] calls do not grow the process"
            or diag "fed ${fed}KB, resident size grew by ${grew}KB (limit ${limit_kb}KB)";
    }
}

done_testing;
