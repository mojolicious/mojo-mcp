package MCP::Primitive;
use Mojo::Base -base, -signatures;

use Carp       qw(croak);
use List::Util qw(min);
use MCP::Server::Context;
use Mojo::JSON   qw(false to_json true);
use Scalar::Util qw(blessed);

use constant MAX_COMPLETIONS => 100;

has cache_scope => 'public';
has cache_ttl   => 0;
has completions => sub { {} };
has icons       => sub { [] };
has meta        => sub { {} };
has scopes      => sub { [] };
has 'title';

sub cache_hints ($self) {
  return {cacheScope => @{$self->scopes} ? 'private' : $self->cache_scope, ttlMs => $self->cache_ttl};
}

# Clones can get other values, so never keep anything derived from an attribute without checking that it still fits
sub clone ($self) { return bless {%$self}, ref $self }

sub complete ($self, $name, $value, $args, $context) {
  my $copy = $self->_with_context($context);
  my $code = $self->completions->{$name} // sub { [] };
  return _then(scalar $copy->$code($value, $args), sub ($values) { $copy->_completion($values) });
}

sub context ($self) { $self->{context} || MCP::Server::Context->new }

sub input_required ($self, $input_requests = undef, $state = undef) {
  croak 'Input required results need input requests or state' unless $input_requests || defined $state;
  my $result = {resultType => 'input_required'};
  $result->{inputRequests} = $input_requests if $input_requests;
  $result->{requestState}  = $state          if defined $state;
  return $result;
}

sub _call ($self, $context, @args) {
  my $copy = $self->_with_context($context);
  return _then(scalar $copy->code->($copy, @args), sub ($result) { $copy->_type_check($result) });
}

sub _completion ($self, $values) {
  my $total = @$values;
  my @first = map {"$_"} @$values[0 .. min($total, MAX_COMPLETIONS) - 1];
  return {completion => {hasMore => $total > MAX_COMPLETIONS ? true : false, total => $total, values => \@first}};
}

sub _entry ($self, $info, %optional) {
  %optional = (%optional, _meta => $self->meta, icons => $self->icons, title => $self->title);
  for my $key (keys %optional) {
    next unless defined(my $value = $optional{$key});
    next if (ref $value eq 'ARRAY' && !@$value) || (ref $value eq 'HASH' && !%$value);
    $info->{$key} = $value;
  }
  return $info;
}

sub _options ($self, $options) {
  return $options if ref $options eq 'HASH';
  croak 'Options have to be a hash reference, such as {annotations => {priority => 1}}';
}

sub _text ($self, $value) {
  return '' unless defined $value;
  return to_json($value) if ref $value eq 'HASH' || ref $value eq 'ARRAY';
  return blessed $value && $value->can('TO_JSON') ? to_json($value) : "$value";
}

sub _then ($result, $cb) {
  return blessed($result) && $result->isa('Mojo::Promise') ? $result->then($cb) : $cb->($result);
}

# A copy for every call, so asynchronous code can keep using the context without it leaking into other requests
sub _with_context ($self, $context) {
  my $copy = $self->clone;
  $copy->{context} = $context;
  return $copy;
}

1;

=encoding utf8

=head1 NAME

MCP::Primitive - Primitive base class

=head1 SYNOPSIS

  package MyMCPPrimitive;
  use Mojo::Base 'MCP::Primitive';

  1;

=head1 DESCRIPTION

L<MCP::Primitive> is a base class for MCP (Model Context Protocol) primitives such as L<MCP::Tool>, L<MCP::Prompt>,
L<MCP::Resource>, L<MCP::ResourceTemplate>, and L<MCP::Skill>.

=head1 ATTRIBUTES

L<MCP::Primitive> implements the following attributes.

=head2 cache_scope

  my $scope  = $primitive->cache_scope;
  $primitive = $primitive->cache_scope('private');

Cache scope advertised for results derived from this primitive, either C<public> for results shared by every caller,
or C<private> for results a gateway may only cache per caller. Defaults to C<public>, and is forced to C<private>
whenever L</"scopes"> is not empty. Lists do not depend on either value, they are C<private> if they can be different
for every caller.

=head2 cache_ttl

  my $ttl    = $primitive->cache_ttl;
  $primitive = $primitive->cache_ttl(60_000);

How long results derived from this primitive may be cached, in milliseconds. Defaults to C<0>, which means results
must be revalidated on every request.

=head2 completions

  my $completions = $primitive->completions;
  $primitive      = $primitive->completions({language => sub ($primitive, $value, $args) { ... }});

Callbacks suggesting values for the arguments of an L<MCP::Prompt> or L<MCP::ResourceTemplate>, keyed by argument
name. They receive what the user has typed so far and a hash reference with the arguments that have already been
filled in, and return an array reference with suggestions, best ones first, or a L<Mojo::Promise> resolving to one.

  completions => {
    language => sub ($prompt, $value, $args) {
      return [grep {/^\Q$value/i} qw(JavaScript Perl Python Ruby)];
    }
  }

=head2 icons

  my $icons  = $primitive->icons;
  $primitive = $primitive->icons([{src => 'https://example.com/icon.png', mimeType => 'image/png', sizes => ['48x48']}]);

Icons a client may display for this primitive, as an array reference. Defaults to no icons.

=head2 meta

  my $meta   = $primitive->meta;
  $primitive = $primitive->meta({'com.example/category' => 'maintenance'});

Additional metadata to list this primitive with, sent as C<_meta>, and for resources also together with the content.
Extensions use this to attach their own information. Defaults to an empty hash reference.

=head2 scopes

  my $scopes = $primitive->scopes;
  $primitive = $primitive->scopes(['mcp:read', 'mcp:write']);

OAuth scopes required to use this primitive, as an array reference; all of them must be granted. Callers without them
still see it in lists, so clients know what to ask the user for, but using it is answered with an error that names the
scopes. To hide a primitive, use the events of L<MCP::Server>, see L<MCP/"Per-caller primitives">.

This is a local authorization policy layered on the HTTP transport's L<MCP::Server::Transport::HTTP/"auth"> hook, not
wire-level MCP metadata, and is only enforced for requests that supply scopes (so it has no effect over stdio). Defaults
to no required scopes.

=head2 title

  my $title  = $primitive->title;
  $primitive = $primitive->title('Deploy to production');

Human-readable name of this primitive for display purposes. Clients fall back to the name if there is none.

=head1 METHODS

L<MCP::Primitive> inherits all methods from L<Mojo::Base> and implements the following new ones.

=head2 cache_hints

  my $hints = $primitive->cache_hints;

The cache hints for results derived from this primitive, based on L</"cache_scope">, L</"cache_ttl">, and L</"scopes">.

=head2 clone

  my $clone = $primitive->clone;

Return a copy of this primitive, so attributes can be changed without changing the original. Values that are references,
such as schemas, are shared by both, so assign a new value instead of changing the data inside of them.

=head2 complete

  my $result = $primitive->complete($name, $value, $args, $context);

Suggests values for an argument with L</"completions">, returning a result with no more than C<100> of them. The result
can be a promise or a direct value.

=head2 context

  my $context = $primitive->context;

Returns the L<MCP::Server::Context> for the current request. Every call gets its own copy of the primitive, so this
keeps working in asynchronous code, but attributes changed by your code are gone after the call.

  # Get controller for requests using the HTTP transport
  my $c = $primitive->context->controller;

=head2 input_required

  my $result = $primitive->input_required($input_requests);
  my $result = $primitive->input_required($input_requests, $state);
  my $result = $primitive->input_required(undef, $state);

Returns an C<input_required> result, asking the client to gather information and call again. At least one of the two
arguments is required.

  return $tool->input_required({
    confirm => {
      method => 'elicitation/create',
      params => {
        message         => 'Really deploy to production?',
        requestedSchema => {type => 'object', properties => {ok => {type => 'boolean'}}}
      }
    }
  }, {target => $args->{target}});

Input requests are keyed by names of your choosing, which the client mirrors back in
L<MCP::Server::Context/"input_responses">. Clients that did not declare the capabilities needed to answer them receive
an error instead, so check L<MCP::Server::Context/"client_capabilities"> first if you have an alternative to offer.

The optional state is any Perl data structure, and is sealed with L<MCP::Server::RequestState> before it travels through
the client, so a retry can pick up where the first call left off without the server having to remember anything. Read it
back with L<MCP::Server::Context/"request_state">. State that cannot be trusted is rejected with an error.

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
