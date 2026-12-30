package MCP::Skill;
use Mojo::Base 'MCP::Primitive', -signatures;

use Carp        qw(croak);
use Digest::SHA qw(sha256_hex);
use List::Util  qw(sum0);
use MCP::Resource;
use Mojo::File;
use Mojo::Util qw(decode url_escape url_unescape);
use Mojolicious::Types;
use YAML::PP;

use constant {MAX_FILES => 512, MAX_SIZE => 16_777_216};

has frontmatter => sub { {} };
has 'path';

sub directory ($self, $uri) {
  my $root = $self->_root;
  return undef unless $uri eq $root || index($uri, "$root/") == 0;

  my %children;
  for my $file (grep { index($_, "$uri/") == 0 } keys %{$self->{files} // {}}) {
    my ($name, $is_dir) = substr($file, length "$uri/") =~ m!^([^/]+)(/?)!;
    $children{"$uri/$name"} = $is_dir ? _directory("$uri/$name") : $self->match($file);
  }
  return keys %children ? [map { $children{$_}->entry } sort keys %children] : undef;
}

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
  my $types = Mojolicious::Types->new;
  $types->type(md => 'text/markdown');
  my %files;
  for my $file (@$files) {
    my $path      = join '/', map { url_escape $_ } @{$file->to_rel($dir)->to_array};
    my $content   = $file->slurp;
    my $mime_type = $types->file_type($path)
      // (defined decode('UTF-8', $content) ? 'text/plain' : 'application/octet-stream');
    $files{"skill://$name/$path"}
      = {content => $content, digest => 'sha256:' . sha256_hex($content), mime_type => $mime_type};
  }
  $self->{files} = \%files;

  return $self->frontmatter($frontmatter);
}

sub match ($self, $uri) {
  return undef unless my $file = ($self->{files} // {})->{$uri};

  my $content     = $file->{content};
  my $frontmatter = $uri eq $self->uri ? $self->frontmatter : {};
  return MCP::Resource->new(
    cache_scope => $self->cache_scope,
    cache_ttl   => $self->cache_ttl,
    code        => sub ($resource) { decode('UTF-8', $content) // $resource->binary_resource($content) },
    description => $frontmatter->{description},
    mime_type   => $file->{mime_type},
    name        => $frontmatter->{name} // _name($uri),
    scopes      => $self->scopes,
    size        => length $content,
    uri         => $uri
  );
}

sub uri ($self) { $self->_root . '/SKILL.md' }

sub _directory ($uri) {
  return MCP::Resource->new(description => undef, mime_type => 'inode/directory', name => _name($uri), uri => $uri);
}

sub _name ($uri) {
  my $bytes = url_unescape $uri =~ s!^.*/!!r;
  return decode('UTF-8', $bytes) // $bytes;
}

sub _parse ($file) {
  croak qq{Invalid encoding in "$file"} unless defined(my $text = decode 'UTF-8', $file->slurp);
  $text =~ s/\r\n/\n/g;
  croak qq{Missing frontmatter in "$file"} unless my ($yaml) = $text =~ /\A---[ \t]*\n(.*?\n)---[ \t]*(?:\n|\z)/s;

  my @docs = eval { YAML::PP->new(boolean => 'JSON::PP')->load_string($yaml) };
  croak qq{Invalid frontmatter in "$file": $@} unless @docs == 1 && ref $docs[0] eq 'HASH';
  return $docs[0];
}

sub _root ($self) { 'skill://' . ($self->frontmatter->{name} // '') }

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

Note that this module is B<EXPERIMENTAL> and might change without warning, because the extension is still in beta!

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

=head2 directory

  my $entries = $skill->directory('skill://code-review');
  my $entries = $skill->directory('skill://code-review/references');

Descriptions of all files and directories directly below the given directory in the format used by the protocol, or
C<undef> if there is no such directory. Directories have the MIME type C<inode/directory>.

=head2 entry

  my $entry = $skill->entry;

Description of the skill in the format used by the protocol, with the digest and size of every file.

=head2 load

  $skill = $skill->load;

Load all files from L</"path"> into memory, except for hidden ones, or throw an exception if this is not a valid skill.
Changes made to the files later on are not picked up until this method is called again.

The directory needs to have the same name as the skill, and may contain up to C<512> files with a total size of 16MiB.

=head2 match

  my $resource = $skill->match('skill://code-review/SKILL.md');

Returns a new L<MCP::Resource> object for the file with the given URI, or C<undef> if there is no such file.

=head2 uri

  my $uri = $skill->uri;

URI of the C<SKILL.md> file, which identifies the skill.

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
