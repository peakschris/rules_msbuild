package main

import (
	"testing"

	"github.com/stretchr/testify/assert"
)

func TestSanitizeCoverageFN(t *testing.T) {
	cases := map[string]string{
		"FN:90,System.Void Ns.C::M(System.String,System.String,System.Boolean)": "FN:90,System.Void Ns.C::M(System.String;System.String;System.Boolean)",
		"FNDA:0,Ns.R Ns.S::decrypt(System.String,System.String&,System.String)": "FNDA:0,Ns.R Ns.S::decrypt(System.String;System.String&;System.String)",
		"FN:12,System.Void Ns.C::M(System.String)":                              "FN:12,System.Void Ns.C::M(System.String)",
		"FNDA:3,System.Void Ns.C::M()":                                          "FNDA:3,System.Void Ns.C::M()",
	}
	for in, want := range cases {
		assert.Equal(t, want, sanitizeCoverageFN(in))
	}
}

func TestRewriteCoverage(t *testing.T) {
	in := "SF:/x/execroot/_main/src/Foo.cs\nFN:5,System.Void Foo::M(System.Int32,System.Int32)\nFNDA:1,System.Void Foo::M(System.Int32,System.Int32)\nDA:5,1\nBRDA:5,0,0,1\nend_of_record"
	want := "SF:src/Foo.cs\nFN:5,System.Void Foo::M(System.Int32;System.Int32)\nFNDA:1,System.Void Foo::M(System.Int32;System.Int32)\nDA:5,1\nBRDA:5,0,0,1\nend_of_record"
	assert.Equal(t, want, rewriteCoverageSF(in))
}
