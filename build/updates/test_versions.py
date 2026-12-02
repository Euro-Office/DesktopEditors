# SPDX-FileCopyrightText: 2026 Euro-Office contributors
# SPDX-License-Identifier: AGPL-3.0-only
"""build/version.sh's update versions sort the way releases do in Sparkle and WinSparkle.

Run: python3 -m unittest discover -s build/updates

The comparators are ports of Sparkle's SUStandardVersionComparator and
WinSparkle's UpdateChecker::CompareVersions, which split a version into
numbers, letters and periods: a number beats letters (9.3.8.1 > 9.3.8rc.1),
and of two versions equal up to the shorter one's end, the longer is older
when its next part is letters (9.3.8rc.1 < 9.3.8) and newer otherwise
(9.3.8.1 > 9.3.8).
"""

import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

VERSION_SH = Path( __file__ ).resolve().parent.parent / "version.sh"

NUMBER, SEPARATOR, STRING = "number", "separator", "string"


def sparkle_type( c ):
    if c.isdigit():
        return NUMBER
    if c == "." or c.isspace() or ( not c.isalnum() and c.isascii() ):
        return SEPARATOR
    return STRING


def winsparkle_type( c ):
    if c == ".":
        return SEPARATOR
    if "0" <= c <= "9":
        return NUMBER
    return STRING


def split( version, char_type ):
    parts = []
    for c in version:
        t = char_type( c )
        if parts and t == parts[ -1 ][ 0 ] and t != SEPARATOR:
            parts[ -1 ][ 1 ] += c
        else:
            parts.append( [ t, c ] )
    return parts


def compare( a, b, char_type ):
    """<0 if a is older than b, 0 if equal, >0 if newer."""
    pa, pb = split( a, char_type ), split( b, char_type )
    for ( ta, va ), ( tb, vb ) in zip( pa, pb ):
        if ta == tb:
            if ta == NUMBER and int( va ) != int( vb ):
                return 1 if int( va ) > int( vb ) else -1
            if ta == STRING and va != vb:
                return 1 if va > vb else -1
        elif ta != STRING and tb == STRING:
            return 1
        elif ta == STRING and tb != STRING:
            return -1
        else:  # number against separator
            return 1 if ta == NUMBER else -1
    if len( pa ) == len( pb ):
        return 0
    longer, sign = ( pa, 1 ) if len( pa ) > len( pb ) else ( pb, -1 )
    return -sign if longer[ min( len( pa ), len( pb ) ) ][ 0 ] == STRING else sign


COMPARATORS = {
    "Sparkle": lambda a, b: compare( a, b, sparkle_type ),
    "WinSparkle": lambda a, b: compare( a, b, winsparkle_type ),
}


def version_sh( *args, version_txt = None ):
    """version.sh's output as a dict; with version_txt, a copy reads that VERSION.txt."""
    with tempfile.TemporaryDirectory() as tmp:
        script = VERSION_SH
        if version_txt is not None:
            ( Path( tmp ) / "build" ).mkdir()
            script = Path( tmp ) / "build" / "version.sh"
            shutil.copy2( VERSION_SH, script )
            ( Path( tmp ) / "VERSION.txt" ).write_text( version_txt + "\n" )
        out = subprocess.run( [ "bash", str( script ), *args ], capture_output = True, text = True, check = True ).stdout
    return dict( line.split( "=", 1 ) for line in out.splitlines() )


def tag( name ):
    return version_sh( "--tag", name )[ "update_version" ]


def dev( run, version_txt ):
    return version_sh( "--dev", str( run ), version_txt = version_txt )[ "update_version" ]


class ComparatorPortTest( unittest.TestCase ):
    """The ports against examples from Sparkle's and WinSparkle's own tests."""

    def test_known_orderings( self ):
        for name, cmp in COMPARATORS.items():
            for older, newer in ( ( "1.0", "1.1" ), ( "1.5b3", "1.5" ), ( "1.5", "1.5.1" ), ( "1.2rc1", "1.2.0" ),
                                  ( "1.0a1", "1.0b1" ), ( "1.9", "1.10" ), ( "1.0", "1.0.1" ) ):
                with self.subTest( comparator = name, older = older, newer = newer ):
                    self.assertLess( cmp( older, newer ), 0 )
                    self.assertGreater( cmp( newer, older ), 0 )
            self.assertEqual( cmp( "9.3.8", "9.3.8" ), 0 )


class VersionShTest( unittest.TestCase ):
    def test_tags( self ):
        for name, product, build, update in (
            ( "v9.3.8", "9.3.8", "0", "9.3.8" ),
            ( "v9.3.8-1", "9.3.8", "1", "9.3.8.1" ),
            ( "v9.3.8-rc.1", "9.3.8", "0~rc.1", "9.3.8rc.1" ),
            ( "v9.3.8-beta.2", "9.3.8", "0~beta.2", "9.3.8beta.2" ),
        ):
            with self.subTest( tag = name ):
                self.assertEqual( version_sh( "--tag", name ),
                                  { "product_version": product, "build_number": build, "update_version": update } )

    def test_dev_builds( self ):
        self.assertEqual( dev( 42, "9.3.9" ), "9.3.9dev.42" )
        self.assertEqual( dev( 42, "9.3.9-rc.1" ), "9.3.9rc.1dev.42" )

    def test_bad_input_fails( self ):
        for args in ( ( "--tag", "9.3.8" ), ( "--tag", "v9.3" ), ( "--dev", "abc" ), () ):
            with self.subTest( args = args ):
                result = subprocess.run( [ "bash", str( VERSION_SH ), *args ], capture_output = True, text = True )
                self.assertNotEqual( result.returncode, 0 )
                self.assertEqual( result.stdout, "" )

    def test_no_dashes( self ):
        # Sparkle 2 ignores everything after a dash, so 9.3.8-rc.1 would equal 9.3.8
        for version in ( tag( "v9.3.8-rc.1" ), tag( "v9.3.8-1" ), dev( 7, "9.3.9-rc.1" ) ):
            self.assertNotIn( "-", version )


class UpdateOrderTest( unittest.TestCase ):
    def assert_ascending( self, versions ):
        for name, cmp in COMPARATORS.items():
            for i, older in enumerate( versions ):
                for newer in versions[ i + 1: ]:
                    with self.subTest( comparator = name, older = older, newer = newer ):
                        self.assertLess( cmp( older, newer ), 0 )
                        self.assertGreater( cmp( newer, older ), 0 )

    def test_releases( self ):
        # beta < rc < final < patch builds < next release
        self.assert_ascending( [ tag( t ) for t in (
            "v9.3.8-beta.1", "v9.3.8-rc.1", "v9.3.8-rc.2", "v9.3.8-rc.10", "v9.3.8",
            "v9.3.8-1", "v9.3.8-2", "v9.3.8-10", "v9.3.9-rc.1", "v9.3.9", "v9.3.10", "v9.4.0",
        ) ] )

    def test_dev_builds( self ):
        # A later run is an update; a dev build sits between the releases around it
        self.assert_ascending( [
            tag( "v9.3.8" ), dev( 9, "9.3.9" ), dev( 10, "9.3.9" ), dev( 472, "9.3.9" ), dev( 480, "9.3.9" ),
            tag( "v9.3.9" ),
        ] )
        self.assert_ascending( [ dev( 5, "9.3.9-rc.1" ), dev( 6, "9.3.9-rc.1" ), tag( "v9.3.9-rc.1" ), tag( "v9.3.9" ) ] )


if __name__ == "__main__":
    unittest.main()
