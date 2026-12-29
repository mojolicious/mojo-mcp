package MCP::Skill;
use Mojo::Base 'MCP::Primitive', -signatures;

use Carp qw(croak);
use CPAN::Meta::YAML;
use Digest::SHA qw(sha256_hex);
use List::Util  qw(sum0);
use MCP::Resource;
use Mojo::File;
use Mojo::JSON qw(false true);
use Mojo::Util qw(decode url_escape);
use Mojolicious::Types;

use constant {MAX_FILES => 512, MAX_SIZE => 16_777_216};

# Values the YAML parser would silently read differently than the parsers used by MCP clients
use constant AMBIGUOUS => qr/
  ^[ ]*(?:-[ ]+)*
  (?:(?:"[^"]*"|'[^']*'|[^\s"'\#-][^:\n]*):[ \t]+)?
  (?:
    [\[{&*!?|>%@`].*                                         # Collections, references, tags, and unusual block scalars
    | (?:null|true|false|yes|no|on|off)                      # Null and booleans
    | (?!\d+(?:\.\d+){2,}\s*$)[-+.\d][-+.\d:_eEoTZ ]*        # Numbers and dates, but not version numbers
    | 0x[\da-f_]+ | [-+]?\.(?:inf|nan)                       # More numbers
    | "(?:[^"\\]|\\[nt"\\])*\\[^nt"\\].*                     # Uncommon escape sequences
  )
  [ \t]*(?:\#.*)?$
/imx;

has frontmatter => sub { {} };
has 'path';

sub entry ($self) {
  my $files = $self->{files} // {};
  my @resources
    = map { {uri => $_, digest => $files->{$_}{digest}, size => length $files->{$_}{content}} } sort keys %$files;
  my $entry = {uri => $self->uri, frontmatter => $self->frontmatter, resources => \@resources};
  my $meta  = $self->meta;
  $entry->{_meta} = $meta if keys %$meta;
  return $entry;
}

sub load ($self) {
  my $dir   = Mojo::File->new($self->path)->to_abs;
  my $files = $dir->list_tree;
  croak qq{Skill "$dir" has more than @{[MAX_FILES]} files} if @$files > MAX_FILES;
  croak qq{Skill "$dir" is larger than @{[MAX_SIZE]} bytes} if sum0(map { -s $_ } @$files) > MAX_SIZE;

  my $file = $dir->child('SKILL.md');
  croak qq{Skill "$dir" has no SKILL.md file} unless -f $file;
  my $frontmatter = _parse($file);
  for my $field (qw(name description)) {
    croak qq{Skill "$dir" has no $field} unless length($frontmatter->{$field} // '') && !ref $frontmatter->{$field};
  }
  my $name = $frontmatter->{name};
  croak qq{Skill "$dir" has an invalid name} unless length $name <= 64 && $name =~ /^[a-z0-9]+(?:-[a-z0-9]+)*\z/;
  croak qq{Skill "$dir" is not named like its directory} unless $name eq $dir->basename;

  # Everything is kept in memory, so the content can never disagree with the digests
  my %files;
  for my $file (@$files) {
    my $path    = join '/', map { url_escape $_ } @{$file->to_rel($dir)->to_array};
    my $content = $file->slurp;
    $files{"skill://$name/$path"} = {content => $content, digest => 'sha256:' . sha256_hex($content)};
  }
  $self->{files} = \%files;

  return $self->frontmatter($frontmatter);
}

sub match ($self, $uri) {
  return undef unless my $file = ($self->{files} // {})->{$uri};

  my $content = $file->{content};
  my $text    = decode 'UTF-8', $content;
  my $types   = Mojolicious::Types->new;
  $types->type(md => 'text/markdown');

  return MCP::Resource->new(
    cache_scope => $self->cache_scope,
    cache_ttl   => $self->cache_ttl,
    code        => sub ($resource) { $text // $resource->binary_resource($content) },
    mime_type   => $types->file_type($uri) // (defined $text ? 'text/plain' : 'application/octet-stream'),
    scopes      => $self->scopes,
    uri         => $uri
  );
}

sub uri ($self) { 'skill://' . ($self->frontmatter->{name} // '') . '/SKILL.md' }

sub _check_blocks ($yaml) {
  while ($yaml =~ s/^([ ]*)([^\n]*:[ \t]+)([>|])-?[ \t]*\n((?:\1[ ]+[^\n]*\n|[ \t]*\n)*)/$1$2''\n/m) {
    my ($style, $text) = ($3, $4);

    # The YAML parser loses blank lines, and extra indentation in folded text
    $text =~ s/\s+\z/\n/;
    return undef if $text =~ /\n[ \t]*\n/ || $text =~ /\A[ \t]*\n/;
    my ($indent) = $text =~ /\A([ ]*)/;
    return undef if $style eq '>' && $text =~ /^$indent[ \t]/m;
  }
  return $yaml;
}

sub _parse ($file) {
  croak qq{Invalid encoding in "$file"} unless defined(my $text = decode 'UTF-8', $file->slurp);
  $text =~ s/\r\n/\n/g;
  croak qq{Missing frontmatter in "$file"} unless $text =~ /\A---[ \t]*\n(.*?\n)---[ \t]*(?:\n|\z)/s;
  my $yaml = $1;

  my $rest = _check_blocks($yaml);
  croak qq{Unsupported block text in the frontmatter of "$file", use a quoted value instead} unless defined $rest;

  # The YAML parser has no booleans, but clients use them for fields such as "user-invocable"
  my %booleans;
  $booleans{$1} = $2 eq 'true' ? true : false while $rest =~ s/^([\w-]+):[ \t]+(true|false)[ \t]*(?:#.*)?$//m;
  croak qq{Unsupported value in the frontmatter of "$file", use quotes: $&} if $rest =~ AMBIGUOUS;

  my $docs = eval { CPAN::Meta::YAML->read_string("---\n$yaml") };
  croak qq{Invalid frontmatter in "$file": $@} unless $docs && @$docs == 1 && ref $docs->[0] eq 'HASH';
  return {%{$docs->[0]}, %booleans};
}

1;

=encoding utf8

=head1 NAME

MCP::Skill - Skill container

=head1 SYNOPSIS

  use MCP::Skill;

  my $skill = MCP::Skill->new(path => '/home/sri/skills/code-review')->load;

=head1 DESCRIPTION

L<MCP::Skill> is a container for L<Agent Skills|https://agentskills.io>, served with the
L<Skills extension|https://modelcontextprotocol.io/extensions/skills/overview> of the Model Context Protocol. A skill is
a directory with a C<SKILL.md> file containing instructions for the model, and optional supporting files.

=head1 ATTRIBUTES

L<MCP::Skill> inherits all attributes from L<MCP::Primitive> and implements the following new ones.

=head2 frontmatter

  my $frontmatter = $skill->frontmatter;
  $skill          = $skill->frontmatter({name => 'code-review', description => 'Review code'});

Metadata from the beginning of the C<SKILL.md> file, usually set by L</"load">.

=head2 path

  my $path = $skill->path;
  $skill   = $skill->path('/home/sri/skills/code-review');

Path of the skill directory.

=head1 METHODS

L<MCP::Skill> inherits all methods from L<MCP::Primitive> and implements the following new ones.

=head2 entry

  my $entry = $skill->entry;

Description of the skill in the format used by the protocol, with the digest and size of every file.

=head2 load

  $skill = $skill->load;

Load all files from L</"path"> into memory, except for hidden ones, or throw an exception if this is not a valid skill.
Changes made to the files later on are not picked up until this method is called again.

The directory needs to have the same name as the skill, and may contain up to C<512> files with a total size of 16MiB.
Only a subset of YAML is supported for the frontmatter, and to make sure that clients see the same values, everything
that could be mistaken for something other than a string has to be quoted. The exception are C<true> and C<false> as
values of top-level fields.

  ---
  name: code-review
  description: "Review code: correctness, tests, and compatibility"
  user-invocable: true
  metadata:
    version: "1.0"
  ---

=head2 match

  my $resource = $skill->match('skill://code-review/SKILL.md');

Returns a new L<MCP::Resource> object for the file with the given URI, or C<undef> if there is no such file.

=head2 uri

  my $uri = $skill->uri;

URI of the C<SKILL.md> file, which identifies the skill.

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
