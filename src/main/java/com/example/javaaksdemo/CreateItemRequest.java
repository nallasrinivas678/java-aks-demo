package com.example.javaaksdemo;

import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.Size;

public record CreateItemRequest(@NotBlank @Size(max = 100) String name) {
}
