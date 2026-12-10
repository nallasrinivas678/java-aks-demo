package com.example.javaaksdemo;

import jakarta.validation.Valid;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.data.domain.Sort;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RestController;
import org.springframework.web.servlet.support.ServletUriComponentsBuilder;

import java.util.List;

@RestController
public class ItemController {

    private final ItemRepository repository;
    private final String region;

    public ItemController(ItemRepository repository, @Value("${app.region}") String region) {
        this.repository = repository;
        this.region = region;
    }

    @GetMapping("/api/hello")
    public String hello() {
        return "Hello from java-aks-demo running in " + region + "!";
    }

    @GetMapping("/api/items")
    public List<Item> items() {
        return repository.findAll(Sort.by("id"));
    }

    @GetMapping("/api/items/{id}")
    public ResponseEntity<Item> item(@PathVariable long id) {
        return ResponseEntity.of(repository.findById(id));
    }

    @PostMapping("/api/items")
    public ResponseEntity<Item> create(@Valid @RequestBody CreateItemRequest request) {
        Item saved = repository.save(new Item(request.name()));
        var location = ServletUriComponentsBuilder.fromCurrentRequest()
                .path("/{id}").buildAndExpand(saved.getId()).toUri();
        return ResponseEntity.created(location).body(saved);
    }
}
