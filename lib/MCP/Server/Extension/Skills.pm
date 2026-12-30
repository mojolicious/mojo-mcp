package MCP::Server::Extension::Skills;
use Mojo::Base 'MCP::Server::Extension', -signatures;

use List::Util     qw(first min);
use MCP::Constants qw(INVALID_PARAMS);
use MCP::Exception;
use MCP::Skill;
use Mojo::JSON qw(true);

has skills => sub { [] };

sub register ($self) {
  my $server = $self->server;
  $server->add_method('resources/directory/read' => sub ($server, @args) { $self->_read_directory(@args) });
  $server->add_method('skills/get'               => sub ($server, @args) { $self->_get(@args) });
  $server->add_method('skills/list'              => sub ($server, @args) { $self->_list(@args) });
}

sub skill ($self, %args) {
  my $skill  = MCP::Skill->new(%args)->load;
  my $server = $self->server;
  push @{$self->skills},      $skill;
  push @{$server->resources}, @{$skill->files};

  # Without a skill there might be no resources, which the extension depends on
  $server->extensions->{'io.modelcontextprotocol/skills'} //= {directoryRead => true};

  return $skill;
}

sub _get ($self, $params, $context) {
  my $uri = $params->{uri} // '';
  _not_found("Skill '$uri' not found") unless my $skill = first { $_->uri eq $uri } @{$self->_skills($context)};
  $context->require_scope(@{$skill->scopes});
  return {skill => $skill->entry, %{$skill->cache_hints}};
}

sub _list ($self, $params, $context) {
  my $all    = $self->_skills($context);
  my @listed = grep { $context->has_scope(@{$_->scopes}) } @$all;

  my $is_private = $self->server->has_subscribers('resources') || grep { @{$_->scopes} } @$all;
  return {
    cacheScope => $is_private ? 'private' : 'public',
    skills     => [map { $_->entry } @listed],
    ttlMs      => min(map { $_->cache_ttl } @listed) // 0
  };
}

sub _not_found ($message) { MCP::Exception->throw_error(INVALID_PARAMS, $message) }

sub _read_directory ($self, $params, $context) {
  my $uri = $params->{uri} // '';
  for my $skill (@{$self->_skills($context)}) {
    next unless my $entries = $skill->directory($uri);
    $context->require_scope(@{$skill->scopes});
    return {resources => $entries, %{$skill->cache_hints}};
  }
  _not_found("Directory '$uri' not found");
}

# A skill is nothing but its files, so it is only there for callers who can see them
sub _skills ($self, $context) {
  my %visible = map { $_->uri => 1 } @{$self->server->primitives('resources', $context)};
  return [grep { $visible{$_->uri} } @{$self->skills}];
}

1;

=encoding utf8

=head1 NAME

MCP::Server::Extension::Skills - Skills extension

=head1 SYNOPSIS

  my $skills = $server->extension('Skills');
  $skills->skill(path => '/home/sri/skills/code-review');

=head1 DESCRIPTION

L<MCP::Server::Extension::Skills> serves L<Agent Skills|https://agentskills.io> with the
L<Skills extension|https://modelcontextprotocol.io/extensions/skills/overview> of the Model Context Protocol. It answers
the C<skills/list>, C<skills/get>, and C<resources/directory/read> methods.

The files of a skill are normal resources of the server. If you hide the C<SKILL.md> file from a caller with the
L<MCP::Server/"resources"> event, the whole skill is gone from the list of skills as well.

Note that this module is B<EXPERIMENTAL> and might change without warning, because the extension is still in beta!

=head1 ATTRIBUTES

L<MCP::Server::Extension::Skills> inherits all attributes from L<MCP::Server::Extension> and implements the following
new ones.

=head2 skills

  my $array = $skills->skills;
  $skills   = $skills->skills([MCP::Skill->new]);

An array reference containing registered skills.

=head1 METHODS

L<MCP::Server::Extension::Skills> inherits all methods from L<MCP::Server::Extension> and implements the following new
ones.

=head2 register

  $skills->register;

Add the methods of the extension to the server.

=head2 skill

  my $skill = $skills->skill(path => '/home/sri/skills/code-review');
  my $skill = $skills->skill(path => '/home/sri/skills/code-review', scopes => ['mcp:review']);

Register a new L<MCP::Skill> object and all of its files with the server, or throw an exception if it is not valid. See
L<MCP::Skill/"load"> for the requirements.

The files are registered right away, so changing the scopes of the skill later on does not protect them. Always pass
everything to this method.

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
