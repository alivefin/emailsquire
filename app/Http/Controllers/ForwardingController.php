<?php

namespace App\Http\Controllers;

use App\Auth\CurrentApiToken;
use App\Auth\DomainScope;
use App\Http\Requests\PutForwardingRequest;
use App\Http\Resources\ForwardingResource;
use App\MailServer\Address\AddressNormalizer;
use App\MailServer\Address\InvalidAddress;
use App\MailServer\Models\Domain;
use App\MailServer\Queries\ForwardingList;
use App\MailServer\Repositories\AliasRepository;
use Illuminate\Http\JsonResponse;
use Illuminate\Http\Request;
use Illuminate\Http\Response;

class ForwardingController extends Controller
{
    /**
     * @response array{data: list<\App\Http\Resources\ForwardingResource>, meta: array{page: int, per_page: int, total: int, last_page: int}}
     */
    public function index(Request $request, Domain $domain, ForwardingList $list, AddressNormalizer $normalizer): JsonResponse
    {
        $q = $request->query('q');
        $kind = $request->query('kind');
        $target = $request->query('target');
        $result = $list->paginate(
            $this->domainScope($request),
            $domain,
            is_string($q) ? $q : null,
            is_string($kind) ? $kind : 'all',
            max(1, $request->integer('page', 1)),
            min(200, max(1, $request->integer('limit', 10))),
            $this->target($target, $normalizer),
        );

        return response()->json([
            'data' => ForwardingResource::collection($result->items())->resolve($request),
            'meta' => [
                'page' => $result->currentPage(),
                'per_page' => $result->perPage(),
                'total' => $result->total(),
                'last_page' => $result->lastPage(),
            ],
        ]);
    }

    /**
     * Replaces the forwarding rows of one source. Answers 201 with the same body when the source had none before
     * (the 201 entry is added by App\OpenApi\ApiDocumentTransformer).
     *
     * @response \App\Http\Resources\ForwardingResource
     */
    public function update(PutForwardingRequest $request, Domain $domain, string $local, AliasRepository $aliases, ForwardingList $list): JsonResponse
    {
        $source = $request->source();
        $scope = $this->domainScope($request);
        $created = $list->find($scope, $domain, $source->address()) === null;

        $aliases->replace($domain, $source, $request->targets(), $request->keepCopy(), $request->redirectMailbox(), $this->reach($request));

        $row = $list->find($scope, $domain, $source->address()) ?? abort(404);

        return (new ForwardingResource($row))->response()->setStatusCode($created ? 201 : 200);
    }

    public function destroy(Request $request, Domain $domain, string $local, AddressNormalizer $normalizer, AliasRepository $aliases): Response
    {
        try {
            $address = $normalizer->addressIn($local, $normalizer->domain($domain->name));
        } catch (InvalidAddress) {
            abort(404);
        }

        $aliases->remove($domain, $address->local, $this->reach($request));

        return response()->noContent();
    }

    /**
     * What limits this change (AliasRepository::replace()): the domains an API token without
     * `forwarding:sensitive` reaches; null, no limit, for a console session and a token that has it.
     */
    private function reach(Request $request): ?DomainScope
    {
        $token = app(CurrentApiToken::class)->get();

        return $token === null || $token->can('forwarding:sensitive') ? null : $this->domainScope($request);
    }

    /** The `target` filter as a normalised address; an empty or invalid one means no filter. */
    private function target(mixed $target, AddressNormalizer $normalizer): ?string
    {
        if (! is_string($target) || trim($target) === '') {
            return null;
        }

        try {
            return $normalizer->target($target)->address();
        } catch (InvalidAddress) {
            return null;
        }
    }
}
